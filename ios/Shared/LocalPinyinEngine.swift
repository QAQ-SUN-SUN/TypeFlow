import Foundation

public struct PinyinQueryResult {
    public let segmentedDisplay: String
    public let candidates: [LocalCandidate]
    public let t9Syllables: [String]

    // Explicit Shift input is a literal spelling, even in a double-pinyin layout.
    static func literalIfShifted(_ raw: String) -> Self? {
        guard raw.utf8.contains(where: { (65...90).contains($0) }),
              raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        // Acronyms embedded in pinyin also need mixed candidates from the dictionary.
        if MixedInputHelper.hasDeliberateMixedCase(raw),
           MixedInputHelper.splitMixedSegments(raw).contains(where: { $0.isUppercaseRun && $0.text.count >= 2 }) {
            return nil
        }
        let literal = LocalCandidate(text: raw, consumedCount: raw.count, baseScore: 0, isPersonal: false)
        return Self(segmentedDisplay: raw, candidates: [literal], t9Syllables: [])
    }
}

/// A host can echo the same edit through textDidChange more than once.
/// Only the letters typed beyond a confirmed spelling are hardware input.
struct ConfirmedLetterBoundary {
    let document: UUID
    let tail: String

    static func lowercaseTail(_ text: String) -> String {
        String(text.reversed().prefix(32).prefix { $0 >= "a" && $0 <= "z" }.reversed())
    }

    init?(document: UUID, before: String, inserted: String) {
        self.document = document
        tail = Self.lowercaseTail(String(before.suffix(32)) + inserted)
        if tail.isEmpty { return nil }
    }

    func pendingLetters(document: UUID, tail: String) -> String? {
        guard self.document == document, tail.hasPrefix(self.tail) else { return nil }
        return String(tail.dropFirst(self.tail.count))
    }
}

/// Lightweight, low-memory (<5 MB) offline Chinese pinyin engine for iOS Keyboard Extension.
/// Supports 26-key full/abbreviated pinyin, multi-word sentence composition, T9 decoding,
/// and seamless candidate reranking with cross-device personal lexicon & learning bundles.
public final class LocalPinyinEngine {
    public static let shared = LocalPinyinEngine()

    private let lock = NSLock()
    private var loaded = false

    // Zero-copy mmap binary dictionary & Wanxiang bigram store (preferred path)
    private var binaryStore: BinaryDictStore?
    private var continuationsBuilt = false
    private var bigramEnabled = true

    public var isUsingBinaryStore: Bool {
        ensureLoaded()
        lock.lock()
        defer { lock.unlock() }
        return binaryStore != nil
    }

    public var binaryMetadata: BinaryDictStore.Metadata? {
        ensureLoaded()
        lock.lock()
        defer { lock.unlock() }
        return binaryStore?.metadata
    }

    public func setBigramEnabled(_ enabled: Bool) {
        lock.lock()
        bigramEnabled = enabled
        lock.unlock()
    }

    public func lookupBigramScore(_ text: String) -> UInt16? {
        ensureLoaded()
        guard bigramEnabled else { return nil }
        return binaryStore?.lookupBigramScore(text: text)
    }

    private struct FuzzyRuleMask: OptionSet {
        let rawValue: UInt8
        static let zhChSh   = FuzzyRuleMask(rawValue: 1 << 0) // zh<->z, ch<->c, sh<->s
        static let nasal    = FuzzyRuleMask(rawValue: 1 << 1) // in<->ing, en<->eng, an<->ang, on->ong
        static let ln       = FuzzyRuleMask(rawValue: 1 << 2) // l<->n
        static let fh       = FuzzyRuleMask(rawValue: 1 << 3) // f<->h
        static let rl       = FuzzyRuleMask(rawValue: 1 << 4) // r<->l
        static let iangUang = FuzzyRuleMask(rawValue: 1 << 5) // ian<->iang, uan<->uang
        static let typo     = FuzzyRuleMask(rawValue: 1 << 6) // oa->ao, ain->ian, aun->uan
    }

    private struct FuzzyTarget {
        let syllable: String
        let rule: FuzzyRuleMask
    }

    // Compact pinyin (e.g. "nihao", "de") -> ranked terms
    private var exactMap: [String: [String]] = [:]
    // Single valid syllables (e.g. "ni", "hao", "zhang")
    private var validSyllables: Set<String> = []
    // Categorized fuzzy/typo syllable map aligned with desktop Rime & FuzzyPinyinOptions
    private var fuzzySyllableMap: [String: [FuzzyTarget]] = [:]
    // Valid syllable prefixes (e.g. "zh", "zho", "zhon") -> top matching syllables
    private var syllablePrefixMap: [String: [String]] = [:]
    // Initials abbreviation (e.g. "nh", "zg", "wzmzd") -> top frequent multi-char words
    private var initialsMap: [String: [String]] = [:]
    // Initials abbreviation -> top frequency-ranked spaced pinyin keys (for mixed full+initial matching)
    private var initialsPinyinKeys: [String: [String]] = [:]
    // Compact multi-syllable pinyin -> frequency rank (0 = most frequent)
    private var exactRank: [String: Int] = [:]
    // T9 digit sequence -> valid syllables (e.g. "64" -> ["ni", "mi"])
    private var t9SyllableMap: [String: [String]] = [:]
    // T9 digit sequence -> exact compact pinyin words (e.g. "64426" -> ["nihao"])
    private var t9WordCodes: [String: [String]] = [:]
    // Mixed Chinese-English dictionary (en_core.tsv): lowercase key -> canonical cased displays
    private var englishExactMap: [String: [String]] = [:]
    // Lightweight English prefix completions (3+ char prefix -> top canonical English words)
    private var englishPrefixMap: [String: [String]] = [:]
    // Lightweight dictionary continuation index (1-char or 2-char Chinese prefix -> top 6 suffixes)
    private var nextWordContinuationMap: [String: [String]] = [:]

    // Lightweight read-only next-letter transition tables for adaptive hit targets (< 300KB total)
    private var pinyinNextCharWeights: [String: [Float]] = [:]
    private var pinyinInitialFreq: [Float] = Array(repeating: 1.0 / 26.0, count: 26)
    private var shuangpinInitialWeights: [PinyinScheme: [Float]] = [:]
    private var shuangpinFinalWeights: [PinyinScheme: [Character: [Float]]] = [:]
    private var englishPrefixNextChars: [String: [Float]] = [:]
    private var englishBigramNextChars: [[Float]] = Array(repeating: Array(repeating: 1.0 / 26.0, count: 26), count: 26)

    private static let uniformLetterProbs: [Float] = Array(repeating: 1.0 / 26.0, count: 26)

    // Exact 26 single-letter shortcodes from rime/typeflow_shortcodes.dict.yaml
    private static let singleLetterShortcodes: [String: String] = [
        "a": "啊", "b": "不", "c": "才", "d": "的", "e": "嗯",
        "f": "发", "g": "个", "h": "和", "i": "以", "j": "就",
        "k": "可", "l": "了", "m": "没", "n": "你", "o": "哦",
        "p": "跑", "q": "去", "r": "人", "s": "是", "t": "他",
        "u": "嗯", "v": "为", "w": "我", "x": "想", "y": "一",
        "z": "在"
    ]

    private static let t9Map: [Character: Character] = [
        "a": "2", "b": "2", "c": "2",
        "d": "3", "e": "3", "f": "3",
        "g": "4", "h": "4", "i": "4",
        "j": "5", "k": "5", "l": "5",
        "m": "6", "n": "6", "o": "6",
        "p": "7", "q": "7", "r": "7", "s": "7",
        "t": "8", "u": "8", "v": "8",
        "w": "9", "x": "9", "y": "9", "z": "9"
    ]

    private let learning: LocalLearningStore

    init(learning: LocalLearningStore = .shared) {
        self.learning = learning
    }

    public func ensureLoaded() {
        loadDictionaries(resourceDirectory: nil, forceReload: false)
    }

    public func loadFromResourceDirectory(_ directory: URL) {
        loadDictionaries(resourceDirectory: directory, forceReload: true)
    }

    private func loadDictionaries(resourceDirectory: URL?, forceReload: Bool) {
        lock.lock()
        if loaded && !forceReload {
            lock.unlock()
            return
        }
        lock.unlock()

        // Preferred zero-copy mmap path (`typeflow_dict.bin` + `typeflow_bigram.bin`)
        if let store = BinaryDictStore(directory: resourceDirectory) {
            loadFromBinaryStore(store)
            return
        }

        let dictURL: URL?
        if let dir = resourceDirectory {
            dictURL = dir.appendingPathComponent("pinyin_core.tsv")
        } else {
            dictURL = Self.locateDictionaryURL()
        }

        guard let url = dictURL,
              let raw = try? String(contentsOf: url, encoding: .utf8) else {
            lock.lock()
            self.binaryStore = nil
            loaded = true
            lock.unlock()
            return
        }

        var exact: [String: [String]] = [:]
        exact.reserveCapacity(65000)
        var rankMap: [String: Int] = [:]
        rankMap.reserveCapacity(65000)
        var syllables = Set<String>()
        syllables.reserveCapacity(500)
        var initials: [String: [String]] = [:]
        initials.reserveCapacity(20000)
        var initialsKeys: [String: [String]] = [:]
        initialsKeys.reserveCapacity(20000)
        var t9Words: [String: [String]] = [:]
        t9Words.reserveCapacity(30000)
        var continuations: [String: [String]] = [:]
        continuations.reserveCapacity(16000)

        var multiRank = 0
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tabIdx = line.firstIndex(of: "\t") else { continue }
            let spacedPinyin = String(line[..<tabIdx])
            let wordsPart = line[line.index(after: tabIdx)...]
            let words = wordsPart.split(separator: ",").map(String.init)
            guard !words.isEmpty else { continue }

            let parts = spacedPinyin.split(separator: " ")
            if parts.count == 1 {
                let syl = String(parts[0])
                syllables.insert(syl)
                exact[syl] = words
            } else {
                let compact = parts.joined()
                exact[compact] = words
                rankMap[compact] = multiRank
                multiRank += 1

                // Build lightweight next-word continuation index from top frequent 2..4-char CJK words
                for w in words.prefix(2) {
                    let chars = Array(w)
                    if chars.count == 2 {
                        let key = String(chars[0])
                        let suffix = String(chars[1])
                        var bucket = continuations[key] ?? []
                        if bucket.count < 6 && !bucket.contains(suffix) {
                            bucket.append(suffix)
                            continuations[key] = bucket
                        }
                    } else if chars.count >= 3 && chars.count <= 4 && continuations.count < 16000 {
                        let key2 = String(chars[0..<2])
                        let suffix = String(chars[2...])
                        var bucket = continuations[key2] ?? []
                        if bucket.count < 6 && !bucket.contains(suffix) {
                            bucket.append(suffix)
                            continuations[key2] = bucket
                        }
                    }
                }

                if parts.count >= 2 && parts.count <= 5 {
                    let abbr = String(parts.compactMap { $0.first })
                    if !abbr.isEmpty {
                        var keyList = initialsKeys[abbr] ?? []
                        if keyList.count < 24 {
                            keyList.append(spacedPinyin)
                            initialsKeys[abbr] = keyList
                        }
                        var bucket = initials[abbr] ?? []
                        if bucket.count < 30 {
                            for w in words.prefix(3) where bucket.count < 30 && !bucket.contains(w) {
                                bucket.append(w)
                            }
                            initials[abbr] = bucket
                        }
                    }
                }

                let digits = Self.toT9Digits(compact)
                if !digits.isEmpty {
                    var codes = t9Words[digits] ?? []
                    if codes.count < 8 && !codes.contains(compact) {
                        codes.append(compact)
                        t9Words[digits] = codes
                    }
                }
            }
        }

        // Build syllable prefix lookup and T9 single-syllable index
        var prefixMap: [String: [String]] = [:]
        var t9SylMap: [String: [String]] = [:]
        let sortedSyllables = syllables.sorted { lhs, rhs in
            let lCount = exact[lhs]?.count ?? 0
            let rCount = exact[rhs]?.count ?? 0
            if lCount != rCount { return lCount > rCount }
            return lhs < rhs
        }
        for syl in sortedSyllables {
            let digits = Self.toT9Digits(syl)
            t9SylMap[digits, default: []].append(syl)
            if syl.count > 1 {
                for len in 1..<syl.count {
                    let pre = String(syl.prefix(len))
                    var list = prefixMap[pre] ?? []
                    if list.count < 8 {
                        list.append(syl)
                        prefixMap[pre] = list
                    }
                }
            }
        }

        // Build categorized fuzzy & common typo syllable map (aligned with FuzzyPinyinOptions & desktop Rime)
        var fuzzyMap: [String: [FuzzyTarget]] = [:]
        func addFuzzy(_ alias: String, canonical: String, rule: FuzzyRuleMask) {
            guard !alias.isEmpty, alias != canonical else { return }
            var list = fuzzyMap[alias] ?? []
            if !list.contains(where: { $0.syllable == canonical && $0.rule == rule }) {
                list.append(FuzzyTarget(syllable: canonical, rule: rule))
                fuzzyMap[alias] = list
            }
        }
        for syl in sortedSyllables {
            // 1. Nasal fuzzy pairs: ing<->in, eng<->en, ang<->an, ong->on (e.g. tin->ting, don->dong)
            if syl.hasSuffix("ing") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "in", canonical: syl, rule: .nasal)
                addFuzzy(stem + "ign", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("eng") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "en", canonical: syl, rule: .nasal)
                addFuzzy(stem + "egn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ang") && !syl.hasSuffix("iang") && !syl.hasSuffix("uang") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "an", canonical: syl, rule: .nasal)
                addFuzzy(stem + "agn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ong") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "on", canonical: syl, rule: .nasal)
                addFuzzy(stem + "ogn", canonical: syl, rule: .nasal)
            } else if (syl.hasSuffix("in") || syl.hasSuffix("en") || syl.hasSuffix("an"))
                        && !syl.hasSuffix("ian") && !syl.hasSuffix("uan") {
                if syllables.contains(syl + "g") {
                    addFuzzy(syl + "g", canonical: syl, rule: .nasal)
                }
            }

            // 2. Compound nasal finals: ian<->iang, uan<->uang
            if syl.hasSuffix("iang") {
                let stem = String(syl.dropLast(4))
                addFuzzy(stem + "ian", canonical: syl, rule: .iangUang)
                addFuzzy(stem + "iagn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("uang") {
                let stem = String(syl.dropLast(4))
                addFuzzy(stem + "uan", canonical: syl, rule: .iangUang)
                addFuzzy(stem + "uagn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ian") {
                addFuzzy(syl + "g", canonical: syl, rule: .iangUang)
            } else if syl.hasSuffix("uan") {
                addFuzzy(syl + "g", canonical: syl, rule: .iangUang)
            }

            // 3. Common fast-typing transpositions from typeflow_pinyin.schema.yaml
            if syl.hasSuffix("ao") && syl.count >= 3 {
                addFuzzy(String(syl.dropLast(2)) + "oa", canonical: syl, rule: .typo)
            }
            if syl.hasSuffix("ian") && syl.count >= 4 {
                addFuzzy(String(syl.dropLast(3)) + "ain", canonical: syl, rule: .typo)
            }
            if syl.hasSuffix("uan") && syl.count >= 4 {
                addFuzzy(String(syl.dropLast(3)) + "aun", canonical: syl, rule: .typo)
            }

            // 4. Flat / retroflex fuzzy initials (zh<->z, ch<->c, sh<->s)
            if syl.hasPrefix("zh") || syl.hasPrefix("ch") || syl.hasPrefix("sh") {
                let flat = String(syl.prefix(1)) + String(syl.dropFirst(2))
                addFuzzy(flat, canonical: syl, rule: .zhChSh)
            } else if (syl.hasPrefix("z") || syl.hasPrefix("c") || syl.hasPrefix("s")) && syl.count >= 2 {
                let retro = String(syl.prefix(1)) + "h" + String(syl.dropFirst(1))
                if syllables.contains(retro) {
                    addFuzzy(retro, canonical: syl, rule: .zhChSh)
                }
            }

            // 5. Lateral / nasal initials (l<->n)
            if syl.hasPrefix("l") && syl.count >= 2 {
                addFuzzy("n" + String(syl.dropFirst(1)), canonical: syl, rule: .ln)
            } else if syl.hasPrefix("n") && syl.count >= 2 {
                addFuzzy("l" + String(syl.dropFirst(1)), canonical: syl, rule: .ln)
            }

            // 6. Labiodental / velar initials (f<->h)
            if syl.hasPrefix("f") && syl.count >= 2 {
                addFuzzy("h" + String(syl.dropFirst(1)), canonical: syl, rule: .fh)
            } else if syl.hasPrefix("h") && syl.count >= 2 {
                addFuzzy("f" + String(syl.dropFirst(1)), canonical: syl, rule: .fh)
            }

            // 7. Retroflex / lateral initials (r<->l)
            if syl.hasPrefix("r") && syl.count >= 2 {
                addFuzzy("l" + String(syl.dropFirst(1)), canonical: syl, rule: .rl)
            } else if syl.hasPrefix("l") && syl.count >= 2 {
                addFuzzy("r" + String(syl.dropFirst(1)), canonical: syl, rule: .rl)
            }
        }

        // Load compact mixed Chinese-English dictionary (en_core.tsv)
        var enExact: [String: [String]] = [:]
        var enPrefix: [String: [String]] = [:]
        var enPrefixNext: [String: [Float]] = [:]
        var enBigram: [[Float]] = Array(repeating: Array(repeating: 0, count: 26), count: 26)

        let enURL: URL?
        if let dir = resourceDirectory {
            enURL = dir.appendingPathComponent("en_core.tsv")
        } else {
            enURL = Self.locateResourceURL(name: "en_core", ext: "tsv")
        }

        if let enURL,
           let enRaw = try? String(contentsOf: enURL, encoding: .utf8) {
            enExact.reserveCapacity(6400)
            var enKeysForPrefix: [(key: String, display: String, priority: Int)] = []
            enKeysForPrefix.reserveCapacity(6400)
            for line in enRaw.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let tabIdx = line.firstIndex(of: "\t") else { continue }
                let key = String(line[..<tabIdx]).lowercased()
                let displays = line[line.index(after: tabIdx)...].split(separator: ",").map(String.init)
                guard key.count >= 2, !displays.isEmpty else { continue }
                enExact[key] = displays
                if key.count >= 4 {
                    let primary = displays[0]
                    let hasUpper = primary.contains(where: \.isUppercase)
                    let prio = hasUpper ? 0 : 1
                    enKeysForPrefix.append((key, primary, prio))
                }

                // Populate lightweight English prefix & 2-gram next-letter transition tables
                let keyBytes = Array(key.utf8)
                if keyBytes.allSatisfy({ $0 >= 97 && $0 <= 122 }) {
                    let hasUpper = displays[0].contains(where: \.isUppercase)
                    let wordWeight: Float = (hasUpper ? 1.4 : 1.0) * (keyBytes.count <= 6 ? 1.5 : 1.0)
                    for i in 0..<(keyBytes.count - 1) {
                        let a = Int(keyBytes[i] - 97)
                        let b = Int(keyBytes[i + 1] - 97)
                        enBigram[a][b] += wordWeight
                    }
                    let maxPre = min(3, keyBytes.count - 1)
                    if maxPre >= 1 {
                        for len in 1...maxPre {
                            let pre = String(key.prefix(len))
                            let nextIdx = Int(keyBytes[len] - 97)
                            if var vec = enPrefixNext[pre] {
                                vec[nextIdx] += wordWeight
                                enPrefixNext[pre] = vec
                            } else {
                                var vec = Array(repeating: Float(0), count: 26)
                                vec[nextIdx] = wordWeight
                                enPrefixNext[pre] = vec
                            }
                        }
                    }
                }
            }
            enKeysForPrefix.sort { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                if lhs.key.count != rhs.key.count { return lhs.key.count < rhs.key.count }
                return lhs.key < rhs.key
            }
            enPrefix.reserveCapacity(12000)
            for entry in enKeysForPrefix {
                let maxPrefixLen = min(entry.key.count - 1, 9)
                guard maxPrefixLen >= 3 else { continue }
                for len in 3...maxPrefixLen {
                    let pre = String(entry.key.prefix(len))
                    var list = enPrefix[pre] ?? []
                    if list.count < 4 && !list.contains(entry.display) {
                        list.append(entry.display)
                        enPrefix[pre] = list
                    }
                }
            }
        }

        // Build lightweight read-only next-letter transition tables (Quanpin + 4 Shuangpin schemes)
        var pyNextWeights: [String: [Float]] = [:]
        pyNextWeights.reserveCapacity(600)
        var pyInitFreq: [Float] = Array(repeating: 0, count: 26)
        for syl in sortedSyllables {
            let bytes = Array(syl.utf8)
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { continue }
            let w = sqrt(Float(max(1, exact[syl]?.count ?? 1)))
            pyInitFreq[Int(bytes[0] - 97)] += w
            if bytes.count > 1 {
                for len in 1..<bytes.count {
                    let pre = String(syl.prefix(len))
                    let nextIdx = Int(bytes[len] - 97)
                    var vec = pyNextWeights[pre] ?? Array(repeating: Float(0), count: 26)
                    vec[nextIdx] += w
                    pyNextWeights[pre] = vec
                }
            }
        }
        Self.normalizeVectorInPlace(&pyInitFreq)
        for key in Array(pyNextWeights.keys) {
            if var vec = pyNextWeights[key] {
                Self.normalizeVectorInPlace(&vec)
                pyNextWeights[key] = vec
            }
        }

        var spInitWeights: [PinyinScheme: [Float]] = [:]
        var spFinalWeights: [PinyinScheme: [Character: [Float]]] = [:]
        let alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyz")
        for scheme in [PinyinScheme.flypy, .ziranma, .mspy, .sogou] {
            var initVec = Array(repeating: Float(0), count: 26)
            var finalMap: [Character: [Float]] = [:]
            for (fi, first) in alphabet.enumerated() {
                var finVec = Array(repeating: Float(0), count: 26)
                var rowSum: Float = 0
                for (si, second) in alphabet.enumerated() {
                    let decoded = Self.decodeShuangpinPair(
                        first: first,
                        second: second,
                        scheme: scheme,
                        validSyllables: syllables
                    )
                    guard !decoded.isEmpty else { continue }
                    var pairW: Float = 0
                    for syl in decoded {
                        pairW += sqrt(Float(max(1, exact[syl]?.count ?? 1)))
                    }
                    finVec[si] += pairW
                    rowSum += pairW
                }
                if rowSum > 0 {
                    initVec[fi] += rowSum
                    Self.normalizeVectorInPlace(&finVec)
                    finalMap[first] = finVec
                }
            }
            Self.normalizeVectorInPlace(&initVec)
            spInitWeights[scheme] = initVec
            spFinalWeights[scheme] = finalMap
        }

        // Keep top 1600 highest-weight English prefixes so memory stays strictly < 300KB without alphabetical bias
        if enPrefixNext.count > 1600 {
            let ranked = enPrefixNext.map { (key: $0.key, total: $0.value.reduce(0, +)) }
                .sorted { $0.total > $1.total }
            var trimmed: [String: [Float]] = [:]
            trimmed.reserveCapacity(1600)
            for item in ranked.prefix(1600) {
                if var vec = enPrefixNext[item.key] {
                    Self.normalizeVectorInPlace(&vec)
                    trimmed[item.key] = vec
                }
            }
            enPrefixNext = trimmed
        } else {
            for key in Array(enPrefixNext.keys) {
                if var vec = enPrefixNext[key] {
                    Self.normalizeVectorInPlace(&vec)
                    enPrefixNext[key] = vec
                }
            }
        }
        for i in 0..<26 {
            Self.normalizeVectorInPlace(&enBigram[i])
        }

        lock.lock()
        self.binaryStore = nil
        self.continuationsBuilt = true
        self.exactMap = exact
        self.exactRank = rankMap
        self.validSyllables = syllables
        self.fuzzySyllableMap = fuzzyMap
        self.syllablePrefixMap = prefixMap
        self.initialsMap = initials
        self.initialsPinyinKeys = initialsKeys
        self.t9SyllableMap = t9SylMap
        self.t9WordCodes = t9Words
        self.englishExactMap = enExact
        self.englishPrefixMap = enPrefix
        self.nextWordContinuationMap = continuations
        self.pinyinNextCharWeights = pyNextWeights
        self.pinyinInitialFreq = pyInitFreq
        self.shuangpinInitialWeights = spInitWeights
        self.shuangpinFinalWeights = spFinalWeights
        self.englishPrefixNextChars = enPrefixNext
        self.englishBigramNextChars = enBigram
        self.loaded = true
        lock.unlock()
    }

    /// Ultra-fast (< 10 ms) cold start from zero-copy mmap `BinaryDictStore`.
    /// Only keeps ~414 single syllables, fuzzy rules, and compact next-letter transition tables in RAM.
    private func loadFromBinaryStore(_ store: BinaryDictStore) {
        let sylInfos = store.allSingleSyllables()
        var syllables = Set<String>()
        syllables.reserveCapacity(sylInfos.count)
        var sylEntryCount: [String: Int] = [:]
        sylEntryCount.reserveCapacity(sylInfos.count)

        let sortedSyllables = sylInfos.sorted { lhs, rhs in
            if lhs.entryCount != rhs.entryCount { return lhs.entryCount > rhs.entryCount }
            if lhs.maxWeightLog != rhs.maxWeightLog { return lhs.maxWeightLog > rhs.maxWeightLog }
            return lhs.syllable < rhs.syllable
        }.map(\.syllable)

        for info in sylInfos {
            syllables.insert(info.syllable)
            sylEntryCount[info.syllable] = info.entryCount
        }

        // Build syllable prefix lookup and T9 single-syllable index
        var prefixMap: [String: [String]] = [:]
        var t9SylMap: [String: [String]] = [:]
        for syl in sortedSyllables {
            let digits = Self.toT9Digits(syl)
            t9SylMap[digits, default: []].append(syl)
            if syl.count > 1 {
                for len in 1..<syl.count {
                    let pre = String(syl.prefix(len))
                    var list = prefixMap[pre] ?? []
                    if list.count < 8 {
                        list.append(syl)
                        prefixMap[pre] = list
                    }
                }
            }
        }

        let fuzzyMap = Self.buildFuzzySyllableMap(sortedSyllables: sortedSyllables, validSyllables: syllables)

        // Build lightweight Quanpin + 4 Shuangpin next-letter transition tables
        var pyNextWeights: [String: [Float]] = [:]
        pyNextWeights.reserveCapacity(600)
        var pyInitFreq: [Float] = Array(repeating: 0, count: 26)
        for syl in sortedSyllables {
            let bytes = Array(syl.utf8)
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { continue }
            let w = sqrt(Float(max(1, sylEntryCount[syl] ?? 1)))
            pyInitFreq[Int(bytes[0] - 97)] += w
            if bytes.count > 1 {
                for len in 1..<bytes.count {
                    let pre = String(syl.prefix(len))
                    let nextIdx = Int(bytes[len] - 97)
                    var vec = pyNextWeights[pre] ?? Array(repeating: Float(0), count: 26)
                    vec[nextIdx] += w
                    pyNextWeights[pre] = vec
                }
            }
        }
        Self.normalizeVectorInPlace(&pyInitFreq)
        for key in Array(pyNextWeights.keys) {
            if var vec = pyNextWeights[key] {
                Self.normalizeVectorInPlace(&vec)
                pyNextWeights[key] = vec
            }
        }

        var spInitWeights: [PinyinScheme: [Float]] = [:]
        var spFinalWeights: [PinyinScheme: [Character: [Float]]] = [:]
        let alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyz")
        for scheme in [PinyinScheme.flypy, .ziranma, .mspy, .sogou] {
            var initVec = Array(repeating: Float(0), count: 26)
            var finalMap: [Character: [Float]] = [:]
            for (fi, first) in alphabet.enumerated() {
                var finVec = Array(repeating: Float(0), count: 26)
                var rowSum: Float = 0
                for (si, second) in alphabet.enumerated() {
                    let decoded = Self.decodeShuangpinPair(
                        first: first,
                        second: second,
                        scheme: scheme,
                        validSyllables: syllables
                    )
                    guard !decoded.isEmpty else { continue }
                    var pairW: Float = 0
                    for syl in decoded {
                        pairW += sqrt(Float(max(1, sylEntryCount[syl] ?? 1)))
                    }
                    finVec[si] += pairW
                    rowSum += pairW
                }
                if rowSum > 0 {
                    initVec[fi] += rowSum
                    Self.normalizeVectorInPlace(&finVec)
                    finalMap[first] = finVec
                }
            }
            Self.normalizeVectorInPlace(&initVec)
            spInitWeights[scheme] = initVec
            spFinalWeights[scheme] = finalMap
        }

        // Build lightweight English prefix & 2-gram next-letter tables via zero-copy key scan
        var enPrefixNext: [String: [Float]] = [:]
        enPrefixNext.reserveCapacity(2400)
        var enBigram: [[Float]] = Array(repeating: Array(repeating: 0, count: 26), count: 26)

        store.forEachEnglishKey { keyBytes, hasUpper, prio in
            let n = keyBytes.count
            guard n >= 2 else { return }
            for i in 0..<n {
                let b = keyBytes[i]
                if b < 97 || b > 122 { return }
            }
            let prioMult: Float
            switch prio {
            case 0: prioMult = 3.0
            case 1, 2: prioMult = 1.8
            case 3, 4: prioMult = 1.4
            case 5: prioMult = 0.9
            default: prioMult = 0.55
            }
            let wordWeight: Float = prioMult * (hasUpper ? 1.25 : 1.0) * (n <= 6 ? 1.4 : 1.0)
            for i in 0..<(n - 1) {
                let a = Int(keyBytes[i] - 97)
                let b = Int(keyBytes[i + 1] - 97)
                enBigram[a][b] += wordWeight
            }
            let maxPre = min(3, n - 1)
            for len in 1...maxPre {
                let pre = String(decoding: UnsafeBufferPointer(start: keyBytes.baseAddress, count: len), as: UTF8.self)
                let nextIdx = Int(keyBytes[len] - 97)
                if var vec = enPrefixNext[pre] {
                    vec[nextIdx] += wordWeight
                    enPrefixNext[pre] = vec
                } else {
                    var vec = Array(repeating: Float(0), count: 26)
                    vec[nextIdx] = wordWeight
                    enPrefixNext[pre] = vec
                }
            }
        }

        if enPrefixNext.count > 1600 {
            let ranked = enPrefixNext.map { (key: $0.key, total: $0.value.reduce(0, +)) }
                .sorted { $0.total > $1.total }
            var trimmed: [String: [Float]] = [:]
            trimmed.reserveCapacity(1600)
            for item in ranked.prefix(1600) {
                if var vec = enPrefixNext[item.key] {
                    Self.normalizeVectorInPlace(&vec)
                    trimmed[item.key] = vec
                }
            }
            enPrefixNext = trimmed
        } else {
            for key in Array(enPrefixNext.keys) {
                if var vec = enPrefixNext[key] {
                    Self.normalizeVectorInPlace(&vec)
                    enPrefixNext[key] = vec
                }
            }
        }
        for i in 0..<26 {
            Self.normalizeVectorInPlace(&enBigram[i])
        }

        lock.lock()
        self.binaryStore = store
        self.continuationsBuilt = false
        // Free legacy heap dictionaries completely
        self.exactMap = [:]
        self.exactRank = [:]
        self.initialsMap = [:]
        self.initialsPinyinKeys = [:]
        self.t9WordCodes = [:]
        self.englishExactMap = [:]
        self.englishPrefixMap = [:]
        self.nextWordContinuationMap = [:]

        self.validSyllables = syllables
        self.fuzzySyllableMap = fuzzyMap
        self.syllablePrefixMap = prefixMap
        self.t9SyllableMap = t9SylMap
        self.pinyinNextCharWeights = pyNextWeights
        self.pinyinInitialFreq = pyInitFreq
        self.shuangpinInitialWeights = spInitWeights
        self.shuangpinFinalWeights = spFinalWeights
        self.englishPrefixNextChars = enPrefixNext
        self.englishBigramNextChars = enBigram
        self.loaded = true
        lock.unlock()
    }

    private static func buildFuzzySyllableMap(
        sortedSyllables: [String],
        validSyllables syllables: Set<String>
    ) -> [String: [FuzzyTarget]] {
        var fuzzyMap: [String: [FuzzyTarget]] = [:]
        func addFuzzy(_ alias: String, canonical: String, rule: FuzzyRuleMask) {
            guard !alias.isEmpty, alias != canonical else { return }
            var list = fuzzyMap[alias] ?? []
            if !list.contains(where: { $0.syllable == canonical && $0.rule == rule }) {
                list.append(FuzzyTarget(syllable: canonical, rule: rule))
                fuzzyMap[alias] = list
            }
        }
        for syl in sortedSyllables {
            if syl.hasSuffix("ing") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "in", canonical: syl, rule: .nasal)
                addFuzzy(stem + "ign", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("eng") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "en", canonical: syl, rule: .nasal)
                addFuzzy(stem + "egn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ang") && !syl.hasSuffix("iang") && !syl.hasSuffix("uang") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "an", canonical: syl, rule: .nasal)
                addFuzzy(stem + "agn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ong") {
                let stem = String(syl.dropLast(3))
                addFuzzy(stem + "on", canonical: syl, rule: .nasal)
                addFuzzy(stem + "ogn", canonical: syl, rule: .nasal)
            } else if (syl.hasSuffix("in") || syl.hasSuffix("en") || syl.hasSuffix("an"))
                        && !syl.hasSuffix("ian") && !syl.hasSuffix("uan") {
                if syllables.contains(syl + "g") {
                    addFuzzy(syl + "g", canonical: syl, rule: .nasal)
                }
            }

            if syl.hasSuffix("iang") {
                let stem = String(syl.dropLast(4))
                addFuzzy(stem + "ian", canonical: syl, rule: .iangUang)
                addFuzzy(stem + "iagn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("uang") {
                let stem = String(syl.dropLast(4))
                addFuzzy(stem + "uan", canonical: syl, rule: .iangUang)
                addFuzzy(stem + "uagn", canonical: syl, rule: .nasal)
            } else if syl.hasSuffix("ian") {
                addFuzzy(syl + "g", canonical: syl, rule: .iangUang)
            } else if syl.hasSuffix("uan") {
                addFuzzy(syl + "g", canonical: syl, rule: .iangUang)
            }

            if syl.hasSuffix("ao") && syl.count >= 3 {
                addFuzzy(String(syl.dropLast(2)) + "oa", canonical: syl, rule: .typo)
            }
            if syl.hasSuffix("ian") && syl.count >= 4 {
                addFuzzy(String(syl.dropLast(3)) + "ain", canonical: syl, rule: .typo)
            }
            if syl.hasSuffix("uan") && syl.count >= 4 {
                addFuzzy(String(syl.dropLast(3)) + "aun", canonical: syl, rule: .typo)
            }

            if syl.hasPrefix("zh") || syl.hasPrefix("ch") || syl.hasPrefix("sh") {
                let flat = String(syl.prefix(1)) + String(syl.dropFirst(2))
                addFuzzy(flat, canonical: syl, rule: .zhChSh)
            } else if (syl.hasPrefix("z") || syl.hasPrefix("c") || syl.hasPrefix("s")) && syl.count >= 2 {
                let retro = String(syl.prefix(1)) + "h" + String(syl.dropFirst(1))
                if syllables.contains(retro) {
                    addFuzzy(retro, canonical: syl, rule: .zhChSh)
                }
            }

            if syl.hasPrefix("l") && syl.count >= 2 {
                addFuzzy("n" + String(syl.dropFirst(1)), canonical: syl, rule: .ln)
            } else if syl.hasPrefix("n") && syl.count >= 2 {
                addFuzzy("l" + String(syl.dropFirst(1)), canonical: syl, rule: .ln)
            }

            if syl.hasPrefix("f") && syl.count >= 2 {
                addFuzzy("h" + String(syl.dropFirst(1)), canonical: syl, rule: .fh)
            } else if syl.hasPrefix("h") && syl.count >= 2 {
                addFuzzy("f" + String(syl.dropFirst(1)), canonical: syl, rule: .fh)
            }

            if syl.hasPrefix("r") && syl.count >= 2 {
                addFuzzy("l" + String(syl.dropFirst(1)), canonical: syl, rule: .rl)
            } else if syl.hasPrefix("l") && syl.count >= 2 {
                addFuzzy("r" + String(syl.dropFirst(1)), canonical: syl, rule: .rl)
            }
        }
        return fuzzyMap
    }

    // MARK: - Unified Dictionary Accessors (BinaryStore + Legacy TSV Fallback)

    private func hasExactWords(for compact: String) -> Bool {
        if let store = binaryStore {
            return store.hasExact(compactPinyin: compact)
        }
        return exactMap[compact] != nil
    }

    private func lookupExactWords(for compact: String, limit: Int = 64) -> [String] {
        if let store = binaryStore {
            return store.lookupExact(compactPinyin: compact, limit: limit).map(\.word)
        }
        guard let list = exactMap[compact] else { return [] }
        return Array(list.prefix(limit))
    }

    private func lookupExactMatches(for compact: String, limit: Int = 64) -> [BinaryDictStore.ExactMatch] {
        if let store = binaryStore {
            return store.lookupExact(compactPinyin: compact, limit: limit)
        }
        guard let list = exactMap[compact] else { return [] }
        return list.prefix(limit).enumerated().map { idx, w in
            BinaryDictStore.ExactMatch(word: w, weightLog: UInt16(max(1024, 14000 - idx * 600)))
        }
    }

    private func lookupInitialsWords(for abbr: String, limit: Int = 24) -> [String] {
        if let store = binaryStore {
            return store.lookupInitials(abbr: abbr, limit: limit).map(\.word)
        }
        return Array((initialsMap[abbr] ?? []).prefix(limit))
    }

    private func lookupEnglishExactWords(for lowercase: String) -> [String] {
        if let store = binaryStore {
            return store.lookupEnglishExact(lowercase: lowercase).map(\.display)
        }
        return englishExactMap[lowercase] ?? []
    }

    private func lookupEnglishPrefixWords(for prefix: String, limit: Int = 4) -> [String] {
        if let store = binaryStore {
            return store.lookupEnglishPrefix(prefix: prefix, limit: limit).map(\.display)
        }
        return Array((englishPrefixMap[prefix] ?? []).prefix(limit))
    }

    private func lookupT9Buckets(for digits: String, limit: Int = 10, maxWordsPerCode: Int = 6) -> [BinaryDictStore.T9WordBucket] {
        if let store = binaryStore {
            return store.lookupT9Words(digits: digits, limit: limit, maxWordsPerCode: maxWordsPerCode)
        }
        guard let codes = t9WordCodes[digits] else { return [] }
        return codes.prefix(limit).compactMap { code in
            guard let words = exactMap[code], !words.isEmpty else { return nil }
            let entries = words.prefix(maxWordsPerCode).enumerated().map { idx, w in
                BinaryDictStore.ExactMatch(word: w, weightLog: UInt16(max(1024, 14000 - idx * 600)))
            }
            return BinaryDictStore.T9WordBucket(compactPinyin: code, entries: entries)
        }
    }

    private func ensureContinuationsBuilt() {
        lock.lock()
        let alreadyBuilt = continuationsBuilt
        let store = binaryStore
        lock.unlock()
        guard !alreadyBuilt, let store else { return }
        let built = store.buildCompactContinuations(maxKeys: 6000)
        lock.lock()
        if !continuationsBuilt {
            self.nextWordContinuationMap = built
            self.continuationsBuilt = true
        }
        lock.unlock()
    }

    private static func locateDictionaryURL() -> URL? {
        locateResourceURL(name: "pinyin_core", ext: "tsv")
    }

    private static func locateResourceURL(name: String, ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Resources") {
            return url
        }
        let bundle = Bundle(for: LocalPinyinEngine.self)
        return bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }

    private static func ruleMask(for options: FuzzyPinyinOptions) -> FuzzyRuleMask {
        guard options.enabled else { return [] }
        var mask: FuzzyRuleMask = [.typo]
        if options.zhChSh { mask.insert(.zhChSh) }
        if options.nasal { mask.insert(.nasal) }
        if options.ln { mask.insert(.ln) }
        if options.fh { mask.insert(.fh) }
        if options.rl { mask.insert(.rl) }
        if options.iangUang { mask.insert(.iangUang) }
        return mask
    }

    private func fuzzyAlternatives(for alias: String, mask: FuzzyRuleMask) -> [String] {
        guard !mask.isEmpty, let targets = fuzzySyllableMap[alias] else { return [] }
        var out: [String] = []
        for target in targets where mask.contains(target.rule) {
            if !out.contains(target.syllable) {
                out.append(target.syllable)
            }
        }
        return out
    }

    // MARK: - Desktop OfflineTools Parity (Calendar & Calculator)

    public static func offlineCalendarText(for code: String, now: Date = Date()) -> String? {
        let format: String
        switch code.lowercased() {
        case "rq": format = "yyyy-MM-dd"
        case "sj": format = "HH:mm"
        case "xq": format = "EEEE"
        default: return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = format
        return formatter.string(from: now)
    }

    public static func evaluateOfflineCalculation(_ expr: String) -> String? {
        let trimmed = expr.replacingOccurrences(of: " ", with: "")
        guard !trimmed.isEmpty else { return nil }
        let chars = Array(trimmed)
        var i = 0
        func number() -> Double? {
            let start = i
            if i < chars.count && chars[i] == "-" { i += 1 }
            while i < chars.count && (chars[i].isNumber || chars[i] == ".") { i += 1 }
            return Double(String(chars[start..<i]))
        }
        func product() -> Double? {
            guard var result = number() else { return nil }
            while i < chars.count && (chars[i] == "*" || chars[i] == "/") {
                let op = chars[i]
                i += 1
                guard let operand = number() else { return nil }
                result = op == "*" ? result * operand : result / operand
            }
            return result
        }
        guard var result = product() else { return nil }
        while i < chars.count {
            let op = chars[i]
            i += 1
            guard op == "+" || op == "-", let operand = product() else { return nil }
            result += op == "+" ? operand : -operand
        }
        guard result.isFinite else { return nil }
        return String(format: "%.12g", locale: Locale(identifier: "en_US_POSIX"), result)
    }

    // MARK: - English keyboard

    static func englishPrefix(before text: String) -> String {
        let prefix = text.reversed().prefix { $0.isASCII && $0.isLetter }
        return prefix.count <= 32 ? String(prefix.reversed()) : ""
    }

    static func isSentenceStart(_ before: String?, hasText: Bool = false) -> Bool {
        guard let before, !before.isEmpty else { return !hasText }
        var separated = false
        for ch in before.reversed() {
            if ch.isNewline { return true }
            if ch.isWhitespace { separated = true; continue }
            if ch == "." { return separated } // URLs and decimals
            if "“”‘’「」『』()[]（）".contains(ch) || ch == "\"" { continue }
            return "!?。！？".contains(ch)
        }
        return true
    }

    func englishCompletions(for typed: String, limit: Int = 8) -> [String] {
        guard typed.count >= 2, Self.englishPrefix(before: typed) == typed, limit > 0 else { return [] }
        ensureLoaded()
        let key = typed.lowercased()
        let words = lookupEnglishExactWords(for: key) + lookupEnglishPrefixWords(for: key, limit: limit)
        var results: [String] = []
        for word in words {
            let display: String
            if typed == typed.uppercased() {
                display = word.uppercased()
            } else if typed.first?.isUppercase == true && word == word.lowercased() {
                display = word.prefix(1).uppercased() + word.dropFirst()
            } else {
                display = word
            }
            if !results.contains(display) { results.append(display) }
            if results.count == limit { break }
        }
        return results
    }

    // MARK: - Auto-Pair Chinese Punctuation

    /// Returns the paired Chinese punctuation string when typing an opening bracket/quote
    /// in Chinese mode so the caller can insert the pair and move the cursor inside.
    public static func autoPairPunctuation(for symbol: String) -> String? {
        switch symbol {
        case "（", "(": return "（）"
        case "【", "[": return "【】"
        case "“", "\"": return "“”"
        case "‘", "'": return "‘’"
        case "《", "<": return "《》"
        default: return nil
        }
    }

    public static func toT9Digits(_ pinyin: String) -> String {
        var out = ""
        out.reserveCapacity(pinyin.count)
        for ch in pinyin.lowercased() {
            if let d = t9Map[ch] { out.append(d) }
        }
        return out
    }

    // MARK: - Synchronous Microsecond Next-Letter Prediction (Adaptive Hit Targets)

    private static func normalizeVectorInPlace(_ vec: inout [Float]) {
        var sum: Float = 0
        for v in vec { sum += v }
        if sum > 1e-6 {
            let inv = 1.0 / sum
            for i in 0..<vec.count { vec[i] *= inv }
        } else {
            let u: Float = 1.0 / Float(max(1, vec.count))
            for i in 0..<vec.count { vec[i] = u }
        }
    }

    private static func finalizeWithFloor(_ raw: [Float], floor: Float = 0.008) -> [Float] {
        var norm = raw
        normalizeVectorInPlace(&norm)
        let scale = max(0, 1.0 - floor * 26.0)
        for i in 0..<26 {
            norm[i] = floor + norm[i] * scale
        }
        return norm
    }

    private static func addWeighted(_ dst: inout [Float], _ src: [Float], weight: Float) {
        guard src.count == 26, dst.count == 26 else { return }
        for i in 0..<26 {
            dst[i] += src[i] * weight
        }
    }

    /// Non-blocking (< 0.05ms) synchronous next-letter probability predictor for the main thread.
    /// Returns a 26-element normalized distribution (`a`...`z`, each >= 0.008) and context confidence in [0, 1].
    public func predictNextLetterWeights(
        composing: String,
        isChineseMode: Bool,
        scheme: PinyinScheme,
        fuzzyOptions: FuzzyPinyinOptions
    ) -> (probs: [Float], confidence: Float) {
        guard lock.try() else {
            return (Self.uniformLetterProbs, 0)
        }
        defer { lock.unlock() }

        guard loaded else {
            return (Self.uniformLetterProbs, 0)
        }

        let cleaned = composing.lowercased().filter { $0 >= "a" && $0 <= "z" }

        // 1. Pure English mode
        if !isChineseMode {
            guard let lastChar = cleaned.last,
                  let lastScalar = lastChar.unicodeScalars.first,
                  lastScalar.value >= 97 && lastScalar.value <= 122 else {
                return (Self.uniformLetterProbs, 0)
            }
            let lastIdx = Int(lastScalar.value - 97)
            let bigram = englishBigramNextChars[lastIdx]
            if cleaned.count <= 3, let preVec = englishPrefixNextChars[cleaned] {
                var accum = Array(repeating: Float(0), count: 26)
                Self.addWeighted(&accum, preVec, weight: 0.78)
                Self.addWeighted(&accum, bigram, weight: 0.22)
                return (Self.finalizeWithFloor(accum), 0.85)
            }
            // Longer English word: blend 3-char suffix if available, else bigram
            if cleaned.count > 3 {
                let tail3 = String(cleaned.suffix(3))
                if let preVec = englishPrefixNextChars[tail3] {
                    var accum = Array(repeating: Float(0), count: 26)
                    Self.addWeighted(&accum, preVec, weight: 0.55)
                    Self.addWeighted(&accum, bigram, weight: 0.45)
                    return (Self.finalizeWithFloor(accum), 0.62)
                }
            }
            return (Self.finalizeWithFloor(bigram), 0.48)
        }

        // 2. Chinese Shuangpin mode (strictly distinguishes initial slot vs final slot)
        if scheme != .quanpin {
            if cleaned.count % 2 == 0 {
                let initVec = shuangpinInitialWeights[scheme] ?? Self.uniformLetterProbs
                let conf: Float = cleaned.isEmpty ? 0.42 : 0.66
                return (Self.finalizeWithFloor(initVec), conf)
            } else if let initialKey = cleaned.last {
                if let finVec = shuangpinFinalWeights[scheme]?[initialKey] {
                    return (Self.finalizeWithFloor(finVec), 0.94)
                }
                // Fallback to English when typing non-shuangpin mixed English
                if let preVec = englishPrefixNextChars[String(cleaned.suffix(min(4, cleaned.count)))] {
                    return (Self.finalizeWithFloor(preVec), 0.50)
                }
                return (Self.uniformLetterProbs, 0.15)
            }
        }

        // 3. Chinese Quanpin mode
        if cleaned.isEmpty {
            return (Self.finalizeWithFloor(pinyinInitialFreq), 0.40)
        }

        let chars = Array(cleaned)
        let maxTail = min(6, chars.count)
        var bestTail = ""
        var bestTailHasNext = false
        var bestTailIsComplete = false

        for len in stride(from: maxTail, through: 1, by: -1) {
            let slice = String(chars[(chars.count - len)...])
            let hasNext = pinyinNextCharWeights[slice] != nil
            let isComplete = validSyllables.contains(slice)
            if hasNext || isComplete {
                bestTail = slice
                bestTailHasNext = hasNext
                bestTailIsComplete = isComplete
                break
            }
        }

        // Seamless English fallback when composing is clearly a non-pinyin English prefix (e.g. "typ", "swi", "doc")
        let isEntireCleanValidPrefixOrSyllable = (pinyinNextCharWeights[cleaned] != nil || validSyllables.contains(cleaned))
        if bestTail.isEmpty || (cleaned.count >= 2 && cleaned.count <= 4 && !isEntireCleanValidPrefixOrSyllable && bestTail.count == 1 && englishPrefixNextChars[cleaned] != nil) {
            let lookupKey = cleaned.count <= 4 ? cleaned : String(cleaned.suffix(4))
            if let enPre = englishPrefixNextChars[lookupKey] {
                var accum = Array(repeating: Float(0), count: 26)
                Self.addWeighted(&accum, enPre, weight: 0.78)
                if let lastVal = cleaned.last?.unicodeScalars.first?.value, lastVal >= 97 && lastVal <= 122 {
                    Self.addWeighted(&accum, englishBigramNextChars[Int(lastVal - 97)], weight: 0.22)
                }
                return (Self.finalizeWithFloor(accum), 0.78)
            }
            if bestTail.isEmpty, let lastVal = cleaned.last?.unicodeScalars.first?.value, lastVal >= 97 && lastVal <= 122 {
                return (Self.finalizeWithFloor(englishBigramNextChars[Int(lastVal - 97)]), 0.42)
            }
        }

        var accum = Array(repeating: Float(0), count: 26)

        // (a) Intra-syllable continuation
        if bestTailHasNext, let nextVec = pinyinNextCharWeights[bestTail] {
            Self.addWeighted(&accum, nextVec, weight: 0.76)
        }

        // (a.2) Fuzzy pinyin branches
        if fuzzyOptions.enabled && !bestTail.isEmpty {
            if fuzzyOptions.zhChSh {
                if bestTail == "z" || bestTail == "c" || bestTail == "s" {
                    if let retro = pinyinNextCharWeights[bestTail + "h"] {
                        Self.addWeighted(&accum, retro, weight: 0.22)
                    }
                    accum[Int(Character("h").asciiValue! - 97)] += 0.22
                } else if bestTail.hasPrefix("zh") || bestTail.hasPrefix("ch") || bestTail.hasPrefix("sh") {
                    let flat = String(bestTail.prefix(1)) + String(bestTail.dropFirst(2))
                    if let flatVec = pinyinNextCharWeights[flat] {
                        Self.addWeighted(&accum, flatVec, weight: 0.20)
                    }
                }
            }
            if fuzzyOptions.nasal {
                if bestTail.hasSuffix("an") || bestTail.hasSuffix("en") || bestTail.hasSuffix("in") || bestTail.hasSuffix("on") {
                    accum[Int(Character("g").asciiValue! - 97)] += 0.35
                }
            }
            if fuzzyOptions.ln {
                if bestTail.hasPrefix("l"), let alt = pinyinNextCharWeights["n" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                } else if bestTail.hasPrefix("n"), let alt = pinyinNextCharWeights["l" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                }
            }
            if fuzzyOptions.fh {
                if bestTail.hasPrefix("f"), let alt = pinyinNextCharWeights["h" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                } else if bestTail.hasPrefix("h"), let alt = pinyinNextCharWeights["f" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                }
            }
            if fuzzyOptions.rl {
                if bestTail.hasPrefix("r"), let alt = pinyinNextCharWeights["l" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                } else if bestTail.hasPrefix("l"), let alt = pinyinNextCharWeights["r" + bestTail.dropFirst()] {
                    Self.addWeighted(&accum, alt, weight: 0.22)
                }
            }
        }

        // (b) Syllable boundary -> next syllable initial
        if bestTailIsComplete {
            let boundaryWeight: Float = bestTailHasNext ? 0.34 : 0.88
            Self.addWeighted(&accum, pinyinInitialFreq, weight: boundaryWeight)
        }

        // (c) Abbreviated initials fallback (e.g. "n" -> "h" for "nh" 你好)
        if bestTail.count == 1 {
            Self.addWeighted(&accum, pinyinInitialFreq, weight: 0.24)
        }

        let confidence: Float
        if bestTailHasNext && !bestTailIsComplete {
            confidence = 0.92
        } else if bestTailHasNext && bestTailIsComplete {
            confidence = 0.72
        } else {
            confidence = 0.58
        }

        return (Self.finalizeWithFloor(accum), confidence)
    }

    // MARK: - Zero-Flicker Main-Thread Incremental Display

    /// Produces an instant (<0.01ms), non-blocking optimistic syllable-segmented display string
    /// while `pinyinQueue` computes full candidates asynchronously, eliminating the raw-vs-segmented
    /// space-jump flicker during rapid two-thumb typing.
    public func quickIncrementalDisplay(
        previousDisplay: String,
        previousRaw: String,
        newRaw: String,
        scheme: PinyinScheme = .quanpin
    ) -> String {
        guard !newRaw.isEmpty else { return "" }
        if newRaw.contains(where: \.isUppercase) { return newRaw }
        if newRaw.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
            return newRaw
        }
        if scheme != .quanpin {
            var parts: [String] = []
            var idx = newRaw.startIndex
            while idx < newRaw.endIndex {
                let next = newRaw.index(idx, offsetBy: 2, limitedBy: newRaw.endIndex) ?? newRaw.endIndex
                parts.append(String(newRaw[idx..<next]))
                idx = next
            }
            return parts.joined(separator: " ")
        }

        // Fast backspace: drop trailing non-space characters while keeping existing syllable spaces intact
        if !previousDisplay.isEmpty && previousRaw.hasPrefix(newRaw) && newRaw.count < previousRaw.count {
            var toDrop = previousRaw.count - newRaw.count
            var chars = Array(previousDisplay)
            while toDrop > 0, let last = chars.popLast() {
                if last != " " { toDrop -= 1 }
            }
            while chars.last == " " { chars.removeLast() }
            if !chars.isEmpty { return String(chars) }
        }

        // Fast prefix commit: drop leading consumed non-space characters while preserving remaining spaces
        if !previousDisplay.isEmpty && previousRaw.hasSuffix(newRaw) && newRaw.count < previousRaw.count {
            var toDrop = previousRaw.count - newRaw.count
            var i = previousDisplay.startIndex
            while toDrop > 0 && i < previousDisplay.endIndex {
                if previousDisplay[i] != " " { toDrop -= 1 }
                i = previousDisplay.index(after: i)
            }
            while i < previousDisplay.endIndex && previousDisplay[i] == " " {
                i = previousDisplay.index(after: i)
            }
            let tail = String(previousDisplay[i...])
            if !tail.isEmpty { return tail }
        }

        // Fast append: preserve all previously segmented syllable boundaries and test only the tail
        if !previousDisplay.isEmpty && newRaw.hasPrefix(previousRaw) && newRaw.count > previousRaw.count {
            let added = newRaw.dropFirst(previousRaw.count)
            var out = previousDisplay
            var canCheckTable = false
            if lock.try() {
                canCheckTable = loaded
                if canCheckTable {
                    for ch in added {
                        let tail: String
                        if let sp = out.lastIndex(of: " ") {
                            tail = String(out[out.index(after: sp)...])
                        } else {
                            tail = out
                        }
                        let combined = tail + String(ch)
                        if validSyllables.contains(combined) || syllablePrefixMap[combined] != nil {
                            out.append(ch)
                        } else if !tail.isEmpty {
                            out.append(" ")
                            out.append(ch)
                        } else {
                            out.append(ch)
                        }
                    }
                    lock.unlock()
                    return out
                }
                lock.unlock()
            }
            return previousDisplay + added
        }

        return newRaw
    }

    // MARK: - 26-Key Pinyin Query (Full Pinyin + Fuzzy + Shuangpin)

    // Disabling learning still permits manual terms and blocked-word filtering.
    // Dictionary-only queries must have no store at all, including during sentence decoding.
    private struct QueryPersonalization {
        let store: LocalLearningStore?
        let allowLearning: Bool
        let prevText: String

        init(store: LocalLearningStore?, code: String, prevText: String) {
            self.store = store
            self.prevText = store == nil ? "" : prevText
            allowLearning = store?.allowsLearning(code: code, context: prevText) ?? false
        }

        func terms(_ code: String) -> [(term: String, weight: Int)] {
            store?.personalTerms(forCompactCode: code, allowLearning: allowLearning) ?? []
        }

        func rank(_ candidates: [LocalCandidate], code: String, fullConsumeCount: Int) -> [LocalCandidate] {
            guard let store else { return candidates.sorted { $0.baseScore > $1.baseScore } }
            return store.rerank(
                candidates: candidates, code: code, prevText: prevText, allowLearning: allowLearning,
                fullConsumeCount: fullConsumeCount, prevContext: LocalLearningStore.trailingHan(prevText, maxLength: 12)
            )
        }
    }

    public func query(
        rawInput: String,
        prevText: String = "",
        scheme: PinyinScheme = .quanpin,
        allowFuzzy: Bool = true,
        fuzzyOptions: FuzzyPinyinOptions? = nil,
        limit: Int = 120,
        dictionaryOnly: Bool = false
    ) -> PinyinQueryResult {
        if let literal = PinyinQueryResult.literalIfShifted(rawInput) { return literal }
        ensureLoaded()

        let rawLetters = rawInput.filter { ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") }
        let deliberateMixedCase = MixedInputHelper.hasDeliberateMixedCase(rawLetters)
        let cleaned = rawInput.lowercased().filter { ($0 >= "a" && $0 <= "z") || $0 == "'" }
        let compact = cleaned.filter { $0 != "'" }
        guard !compact.isEmpty else {
            return PinyinQueryResult(segmentedDisplay: "", candidates: [], t9Syllables: [])
        }

        let personalization = QueryPersonalization(store: dictionaryOnly ? nil : learning, code: compact, prevText: prevText)
        if scheme != .quanpin {
            return queryShuangpin(rawCompact: compact, rawLetters: rawLetters, scheme: scheme, limit: limit, personalization: personalization)
        }

        let resolvedFuzzy = fuzzyOptions ?? (allowFuzzy ? .default : .disabled)
        let fuzzyMask = Self.ruleMask(for: resolvedFuzzy)

        let rawSegments = segment(cleaned, fuzzyMask: fuzzyMask)
        // Canonicalize non-valid fuzzy segments (e.g. "tin" -> "ting") so display & lookups match desktop Rime
        let segments: [String] = rawSegments.map { seg in
            if validSyllables.contains(seg) { return seg }
            if !fuzzyMask.isEmpty, let canon = fuzzyAlternatives(for: seg, mask: fuzzyMask).first { return canon }
            return seg
        }
        let display = segments.joined(separator: " ")
        let canonicalCompact = segments.joined()

        var collected: [LocalCandidate] = []
        var seen = Set<String>()

        func appendCandidate(_ text: String, consumed: Int, score: Double, personal: Bool = false) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            collected.append(LocalCandidate(text: text, consumedCount: consumed, baseScore: score, isPersonal: personal))
        }

        // 0. Exact 26 single-letter shortcodes (rime/typeflow_shortcodes.dict.yaml)
        if compact.count == 1, let shortcode = Self.singleLetterShortcodes[compact] {
            appendCandidate(shortcode, consumed: 1, score: 126.0)
        }

        // 0.5 Offline calendar tools parity (rq -> yyyy-MM-dd, sj -> HH:mm, xq -> 星期X)
        if let calendarText = Self.offlineCalendarText(for: compact) {
            appendCandidate(calendarText, consumed: compact.count, score: 124.0)
        }

        // 1. Pinned abbreviations, mixed terms, and personal synced/learned entries matching full input
        if personalization.allowLearning, let pinned = personalization.store?.activePin(forCode: compact) {
            appendCandidate(pinned, consumed: compact.count, score: 150.0, personal: true)
        }
        if personalization.allowLearning, canonicalCompact != compact, let pinned = personalization.store?.activePin(forCode: canonicalCompact) {
            appendCandidate(pinned, consumed: compact.count, score: 148.0, personal: true)
        }
        if personalization.allowLearning, let learning = personalization.store {
            for (idx, item) in learning.mixedTermsForCode(compact).enumerated() {
                appendCandidate(item.term, consumed: compact.count, score: 133.0 - Double(idx), personal: true)
            }
        }
        for (idx, item) in personalization.terms(compact).enumerated() {
            appendCandidate(item.term, consumed: compact.count, score: 132.0 - Double(idx), personal: true)
        }
        if canonicalCompact != compact {
            for (idx, item) in personalization.terms(canonicalCompact).enumerated() {
                appendCandidate(item.term, consumed: compact.count, score: 128.0 - Double(idx), personal: true)
            }
        }

        // 1.5 Deliberate mixed CJK-English input (e.g. "woquKTVla" -> "我去KTV啦", "AIshurufa" -> "AI输入法", "GitHub", "TypeFlow")
        if deliberateMixedCase {
            let mixedCandidates = composeMixedCJKAndEnglish(
                rawLetters: rawLetters,
                compact: compact,
                fuzzyMask: fuzzyMask,
                personalization: personalization
            )
            for (idx, text) in mixedCandidates.enumerated() {
                appendCandidate(text, consumed: compact.count, score: 136.0 - Double(idx) * 1.5)
            }
        }

        // 2. Exact full match in static core dictionary
        let exactWords = lookupExactWords(for: compact, limit: 48)
        let fuzzyExactWords = canonicalCompact != compact ? lookupExactWords(for: canonicalCompact, limit: 36) : []
        let hasExactChinese = !exactWords.isEmpty || !fuzzyExactWords.isEmpty
        let allRawSegmentsValid = !rawSegments.isEmpty && rawSegments.allSatisfy { validSyllables.contains($0) }

        if !exactWords.isEmpty {
            for (idx, w) in exactWords.enumerated() {
                appendCandidate(w, consumed: compact.count, score: 118.0 - Double(idx) * 0.8)
            }
        }
        if !fuzzyExactWords.isEmpty {
            for (idx, w) in fuzzyExactWords.enumerated() {
                appendCandidate(w, consumed: compact.count, score: 114.0 - Double(idx) * 0.8)
            }
        }

        // 2.2 Mixed Chinese-English dictionary (full melt_eng parity)
        let enWords = compact.count >= 2 ? lookupEnglishExactWords(for: compact) : []
        if !enWords.isEmpty {
            let primaryHasUpper = enWords[0].contains(where: \.isUppercase)
            let baseScore: Double
            if deliberateMixedCase {
                baseScore = 134.0
            } else if !hasExactChinese && !allRawSegmentsValid {
                baseScore = 123.0
            } else if !hasExactChinese && primaryHasUpper {
                baseScore = 113.0
            } else {
                baseScore = 106.0
            }
            for (idx, w) in enWords.prefix(2).enumerated() {
                let guarded = !deliberateMixedCase
                    && MixedInputHelper.isShortASCIIGuarded(code: compact, text: w)
                    && personalization.store?.isPinned(code: compact, text: w) != true
                let adjustedBase = guarded ? min(baseScore, 88.0) : baseScore
                appendCandidate(w, consumed: compact.count, score: adjustedBase - Double(idx) * 1.5)
            }
        }
        if compact.count >= 3 && !hasExactChinese {
            let enPrefixes = lookupEnglishPrefixWords(for: compact, limit: 4)
            let prefixBase: Double = allRawSegmentsValid ? 68.0 : 94.0
            for (idx, w) in enPrefixes.prefix(4).enumerated() {
                let guarded = !deliberateMixedCase
                    && MixedInputHelper.isShortASCIIGuarded(code: compact, text: w)
                    && personalization.store?.isPinned(code: compact, text: w) != true
                let adjustedBase = guarded ? min(prefixBase, 84.0) : prefixBase
                appendCandidate(w, consumed: compact.count, score: adjustedBase - Double(idx) * 1.5)
            }
        }

        // 2.5 Single-syllable fuzzy expansion (e.g. "xin" -> "xing", "tin" -> "ting", "lan" -> "nan")
        if !fuzzyMask.isEmpty && segments.count == 1 {
            let alts = fuzzyAlternatives(for: rawSegments[0], mask: fuzzyMask)
            for (aIdx, alt) in alts.prefix(4).enumerated() where alt != canonicalCompact {
                let altWords = lookupExactWords(for: alt, limit: 20)
                for (idx, w) in altWords.enumerated() {
                    appendCandidate(w, consumed: compact.count, score: 98.0 - Double(aIdx) * 3.0 - Double(idx) * 0.8)
                }
            }
        }

        // 3. Multi-syllable composition & mixed full+initial matching
        if segments.count >= 2 {
            let hasIncompleteSegment = segments.contains { !validSyllables.contains($0) }
            if segments.count <= 5 && (hasIncompleteSegment || !hasExactChinese) {
                let mixed = mixedMatches(for: segments, maxWords: 24)
                let baseScore: Double = hasExactChinese ? 98.0 : 114.0
                for (idx, w) in mixed.enumerated() {
                    appendCandidate(w, consumed: compact.count, score: baseScore - Double(idx) * 0.85)
                }
            }

            let composedList = composeSentences(segments: segments, maxResults: 5, personalization: personalization)
            for (idx, composed) in composedList.enumerated() {
                appendCandidate(composed, consumed: compact.count, score: 112.0 - Double(idx) * 1.8)
            }

            // Also check fuzzy variants for 2..3-syllable words across all enabled fine-grained fuzzy pairs
            if !fuzzyMask.isEmpty && segments.count <= 3 {
                var perSegAlts: [[String]] = []
                for i in 0..<segments.count {
                    let alts = fuzzyAlternatives(for: rawSegments[i], mask: fuzzyMask).filter { $0 != segments[i] }
                    perSegAlts.append(Array(alts.prefix(3)))
                }
                // Single-segment fuzzy flip (e.g. "xinjian" <-> "xingjian", "lanhai" <-> "nanhai")
                for i in 0..<segments.count {
                    for alt in perSegAlts[i] {
                        var variantSegs = segments
                        variantSegs[i] = alt
                        let variantCode = variantSegs.joined()
                        let words = lookupExactWords(for: variantCode, limit: 10)
                        for (idx, w) in words.enumerated() {
                            appendCandidate(w, consumed: compact.count, score: 105.0 - Double(idx) * 1.0)
                        }
                    }
                }
                // Simultaneous 2-syllable fuzzy flip for 2-char words (e.g. "zisi" -> "zhishi", "fahei" -> "huafei")
                if segments.count == 2 && !perSegAlts[0].isEmpty && !perSegAlts[1].isEmpty {
                    for alt0 in perSegAlts[0].prefix(2) {
                        for alt1 in perSegAlts[1].prefix(2) {
                            let variantCode = alt0 + alt1
                            let words = lookupExactWords(for: variantCode, limit: 6)
                            for (idx, w) in words.enumerated() {
                                appendCandidate(w, consumed: compact.count, score: 103.0 - Double(idx) * 1.0)
                            }
                        }
                    }
                }
            }

            // Prefix phrase matches (longest down to 1 syllable) using raw segment lengths for exact consume count
            var prefixCode = ""
            var rawConsumed = 0
            var prefixChunks: [(segCount: Int, code: String, rawLen: Int)] = []
            for idx in 0..<segments.count {
                prefixCode += segments[idx]
                rawConsumed += rawSegments[idx].count
                prefixChunks.append((idx + 1, prefixCode, rawConsumed))
            }
            for chunk in prefixChunks.reversed() where chunk.rawLen < compact.count {
                for (idx, item) in personalization.terms(chunk.code).prefix(4).enumerated() {
                    appendCandidate(item.term, consumed: chunk.rawLen, score: 94.0 + Double(chunk.rawLen) - Double(idx), personal: true)
                }
                let isFirstSyl = (chunk.segCount == 1)
                let cap = isFirstSyl ? 60 : 16
                let words = lookupExactWords(for: chunk.code, limit: cap)
                if !words.isEmpty {
                    for (idx, w) in words.enumerated() {
                        appendCandidate(w, consumed: chunk.rawLen, score: (isFirstSyl ? 76.0 : 86.0 + Double(chunk.rawLen)) - Double(idx) * 0.65)
                    }
                }
                if chunk.segCount >= 2 && chunk.segCount <= 5 {
                    let subSegs = Array(segments.prefix(chunk.segCount))
                    let subMixed = mixedMatches(for: subSegs, maxWords: 16)
                    for (idx, w) in subMixed.enumerated() {
                        appendCandidate(w, consumed: chunk.rawLen, score: 83.0 + Double(chunk.segCount) * 2.0 - Double(idx) * 0.75)
                    }
                }
            }
        }

        // 4. Abbreviated initials match (e.g. "nh" -> "你好", "zg" -> "中国", "wzmzd" -> "我怎么知道", "nsmsh" -> "你什么时候")
        if compact.count >= 2 && compact.count <= 5 {
            let abbrWords = lookupInitialsWords(for: compact, limit: 24)
            if !abbrWords.isEmpty {
                let abbrBase: Double = (hasExactChinese || allRawSegmentsValid) ? 92.0 : 115.0
                for (idx, w) in abbrWords.enumerated() {
                    appendCandidate(w, consumed: compact.count, score: abbrBase - Double(idx) * 0.85)
                }
            }
        }

        // 4.5 Fast typo recovery for rapid typing (adjacent swap or QWERTY neighbor) when no direct/canonical/English hit
        if !hasExactChinese && enWords.isEmpty && compact.count >= 3 && compact.count <= 10 {
            var typoHits = 0
            for variant in Self.typoVariants(for: compact) {
                let words = lookupExactWords(for: variant, limit: 3)
                if !words.isEmpty {
                    for (idx, w) in words.enumerated() {
                        appendCandidate(w, consumed: compact.count, score: 102.0 - Double(idx) * 1.2)
                        typoHits += 1
                    }
                    if typoHits >= 6 { break }
                }
            }
        }

        // 5. Partial syllable prefix completion (e.g. "zhon" -> "zhong" -> "中", "w" -> "我/为/无...")
        if segments.count == 1, !hasExactWords(for: canonicalCompact), let prefixSyls = syllablePrefixMap[compact] {
            for (sIdx, syl) in prefixSyls.prefix(8).enumerated() {
                let chars = lookupExactWords(for: syl, limit: 16)
                for (cIdx, ch) in chars.enumerated() {
                    appendCandidate(ch, consumed: compact.count, score: 74.0 - Double(sIdx) * 2.5 - Double(cIdx) * 0.6)
                }
            }
        }

        // 6. First syllable / initial single characters fallback (rich set for candidate strip & expanded grid)
        if let firstCanon = segments.first, let firstRaw = rawSegments.first, firstRaw.count < compact.count {
            let chars = lookupExactWords(for: firstCanon, limit: 64)
            if !chars.isEmpty {
                for (idx, ch) in chars.enumerated() {
                    appendCandidate(ch, consumed: firstRaw.count, score: 64.0 - Double(idx) * 0.45)
                }
            } else {
                if firstRaw.count == 1, let shortcode = Self.singleLetterShortcodes[firstRaw] {
                    appendCandidate(shortcode, consumed: 1, score: 70.0)
                }
                if let prefixSyls = syllablePrefixMap[firstRaw] {
                    let maxSyls = firstRaw.count == 1 ? 6 : 4
                    let perSyl = firstRaw.count == 1 ? 10 : 12
                    for (sIdx, syl) in prefixSyls.prefix(maxSyls).enumerated() {
                        let sylChars = lookupExactWords(for: syl, limit: perSyl)
                        for (cIdx, ch) in sylChars.enumerated() {
                            appendCandidate(ch, consumed: firstRaw.count, score: 58.0 - Double(sIdx) * 2.2 - Double(cIdx) * 0.55)
                        }
                    }
                }
            }
        }

        var reranked = personalization.rank(collected, code: canonicalCompact, fullConsumeCount: compact.count)
        // Speculative anti-pollution safeguard: never allow a speculative phrase to displace a non-speculative Top-1
        if let learning = personalization.store, reranked.count >= 2,
           learning.isSpeculative(code: canonicalCompact, text: reranked[0].text),
           !learning.isPinned(code: canonicalCompact, text: reranked[0].text),
           let firstNonSpecIdx = reranked.firstIndex(where: { !learning.isSpeculative(code: canonicalCompact, text: $0.text) }) {
            let promoted = reranked.remove(at: firstNonSpecIdx)
            reranked.insert(promoted, at: 0)
        }
        let withEmojis = Self.injectEmojiSuggestions(
            into: reranked,
            compactCode: canonicalCompact,
            fullConsumeCount: compact.count
        )
        return PinyinQueryResult(
            segmentedDisplay: deliberateMixedCase ? rawLetters : display,
            candidates: Array(withEmojis.prefix(limit)),
            t9Syllables: []
        )
    }

    private func composeMixedCJKAndEnglish(
        rawLetters: String,
        compact: String,
        fuzzyMask: FuzzyRuleMask,
        personalization: QueryPersonalization
    ) -> [String] {
        var results: [String] = []
        var seen = Set<String>()
        func add(_ text: String) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            results.append(text)
        }

        add(rawLetters)
        let runs = MixedInputHelper.splitMixedSegments(rawLetters)
        let hasMultiCharUpperRun = runs.contains { $0.isUppercaseRun && $0.text.count >= 2 }
        let hasLowerRun = runs.contains { !$0.isUppercaseRun }

        if hasMultiCharUpperRun && hasLowerRun {
            // Interleaved uppercase acronym + lowercase pinyin (e.g. "woquKTVla" -> "我去KTV啦", "AIshurufa" -> "AI输入法")
            var partsOptions: [[String]] = []
            var decodedAnyChinese = false
            for run in runs {
                if run.isUppercaseRun {
                    partsOptions.append([run.text])
                } else {
                    let lower = run.text.lowercased()
                    let decoded = decodeLowercaseMixedSegment(lower, fuzzyMask: fuzzyMask, personalization: personalization)
                    if !decoded.isEmpty {
                        decodedAnyChinese = true
                        partsOptions.append(decoded)
                    } else {
                        partsOptions.append([run.text])
                    }
                }
            }
            if decodedAnyChinese {
                var combos: [String] = [""]
                for opts in partsOptions {
                    var next: [String] = []
                    for prefix in combos {
                        for opt in opts.prefix(2) {
                            next.append(prefix + opt)
                            if next.count >= 4 { break }
                        }
                        if next.count >= 4 { break }
                    }
                    combos = next
                }
                for item in combos {
                    add(item)
                }
            }
        }

        for w in lookupEnglishExactWords(for: compact).prefix(2) { add(w) }
        return results
    }

    private func decodeLowercaseMixedSegment(
        _ lower: String,
        fuzzyMask: FuzzyRuleMask,
        personalization: QueryPersonalization
    ) -> [String] {
        guard !lower.isEmpty else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        func add(_ text: String) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            out.append(text)
        }

        for w in lookupExactWords(for: lower, limit: 2) { add(w) }
        let segs = segment(lower, fuzzyMask: fuzzyMask).map { seg -> String in
            if validSyllables.contains(seg) { return seg }
            if !fuzzyMask.isEmpty, let canon = fuzzyAlternatives(for: seg, mask: fuzzyMask).first { return canon }
            return seg
        }
        let canon = segs.joined()
        if canon != lower {
            for w in lookupExactWords(for: canon, limit: 2) { add(w) }
        }
        if segs.count >= 2 {
            for composed in composeSentences(segments: segs, maxResults: 2, personalization: personalization) {
                add(composed)
            }
        }
        if out.isEmpty, lower.count == 1, let sc = Self.singleLetterShortcodes[lower] {
            add(sc)
        }
        return out
    }

    // MARK: - Shuangpin (双拼) Query Engine (Flypy / Ziranma / MSPY / Sogou)

    private func queryShuangpin(
        rawCompact: String,
        rawLetters: String = "",
        scheme: PinyinScheme,
        limit: Int,
        personalization: QueryPersonalization
    ) -> PinyinQueryResult {
        let chars = Array(rawCompact)
        var pairSyllables: [[String]] = []
        var pairLengths: [Int] = []

        var idx = 0
        while idx < chars.count {
            if idx + 1 < chars.count {
                let first = chars[idx]
                let second = chars[idx + 1]
                let decoded = decodeShuangpinPair(first: first, second: second, scheme: scheme)
                if !decoded.isEmpty {
                    pairSyllables.append(decoded)
                    pairLengths.append(2)
                    idx += 2
                    continue
                }
            }
            // Trailing single key or unmapped key: treat as initial prefix for live completion
            let single = String(chars[idx])
            let initial = Self.shuangpinInitial(for: chars[idx], scheme: scheme)
            let prefixMatches = syllablePrefixMap[initial] ?? (validSyllables.contains(single) ? [single] : [])
            pairSyllables.append(prefixMatches.isEmpty ? [single] : Array(prefixMatches.prefix(4)))
            pairLengths.append(1)
            idx += 1
        }

        let primarySegments = pairSyllables.map { $0.first ?? "" }
        let display = primarySegments.joined(separator: " ")
        let primaryCompact = primarySegments.joined()

        var collected: [LocalCandidate] = []
        var seen = Set<String>()
        func appendCandidate(_ text: String, consumed: Int, score: Double, personal: Bool = false) {
            guard !text.isEmpty, seen.insert(text).inserted else { return }
            collected.append(LocalCandidate(text: text, consumedCount: consumed, baseScore: score, isPersonal: personal))
        }

        // Expand up to 16 full-pinyin combinations across ambiguous pairs (e.g. Flypy "k" = ing/uai)
        var combos: [[String]] = [[]]
        for options in pairSyllables {
            let capped = Array(options.prefix(2))
            var next: [[String]] = []
            for prefix in combos {
                for opt in capped {
                    next.append(prefix + [opt])
                    if next.count >= 16 { break }
                }
                if next.count >= 16 { break }
            }
            combos = next
        }

        // 1. Exact full-length phrase matches across decoded combinations
        var hasShuangpinExact = false
        for (cIdx, segs) in combos.enumerated() {
            let code = segs.joined()
            for (pIdx, item) in personalization.terms(code).prefix(4).enumerated() {
                hasShuangpinExact = true
                appendCandidate(item.term, consumed: rawCompact.count, score: 132.0 - Double(cIdx) - Double(pIdx), personal: true)
            }
            let cap = segs.count == 1 ? 60 : 32
            let words = lookupExactWords(for: code, limit: cap)
            if !words.isEmpty {
                hasShuangpinExact = true
                for (wIdx, w) in words.enumerated() {
                    appendCandidate(w, consumed: rawCompact.count, score: 118.0 - Double(cIdx) * 1.5 - Double(wIdx) * 0.7)
                }
            }
        }

        // 1.5 Mixed Chinese-English candidates in Shuangpin mode (e.g. "iphone", "docker", "github", "ok")
        let deliberateMixedCase = MixedInputHelper.hasDeliberateMixedCase(rawLetters)
        if deliberateMixedCase {
            appendCandidate(rawLetters, consumed: rawCompact.count, score: 134.0)
        }
        if rawCompact.count >= 2 {
            let enWords = lookupEnglishExactWords(for: rawCompact)
            let allPairsComplete = pairLengths.allSatisfy { $0 == 2 }
            let enScore: Double = deliberateMixedCase ? 134.0 : ((!hasShuangpinExact && !allPairsComplete) ? 120.0 : (hasShuangpinExact ? 104.0 : 114.0))
            for (idx, w) in enWords.prefix(2).enumerated() {
                let guarded = !deliberateMixedCase
                    && MixedInputHelper.isShortASCIIGuarded(code: rawCompact, text: w)
                    && personalization.store?.isPinned(code: rawCompact, text: w) != true
                let adjusted = guarded ? min(enScore, 88.0) : enScore
                appendCandidate(w, consumed: rawCompact.count, score: adjusted - Double(idx) * 1.5)
            }
        }

        // 2. Multi-syllable sentence composition
        if primarySegments.count >= 2 {
            for (cIdx, segs) in combos.prefix(4).enumerated() {
                let composed = composeSentences(segments: segs, maxResults: 1, personalization: personalization).first ?? ""
                if !composed.isEmpty {
                    appendCandidate(composed, consumed: rawCompact.count, score: 110.0 - Double(cIdx) * 2.0)
                }
            }

            // Prefix phrase matches (word-by-word commit in Shuangpin raw char counts)
            for endIdx in stride(from: primarySegments.count - 1, through: 1, by: -1) {
                let rawLen = pairLengths[0..<endIdx].reduce(0, +)
                guard rawLen < rawCompact.count else { continue }
                let prefixCode = primarySegments[0..<endIdx].joined()
                for (pIdx, item) in personalization.terms(prefixCode).prefix(3).enumerated() {
                    appendCandidate(item.term, consumed: rawLen, score: 94.0 + Double(endIdx) - Double(pIdx), personal: true)
                }
                let cap = (endIdx == 1) ? 48 : 10
                let words = lookupExactWords(for: prefixCode, limit: cap)
                if !words.isEmpty {
                    for (wIdx, w) in words.enumerated() {
                        appendCandidate(w, consumed: rawLen, score: (endIdx == 1 ? 74.0 : 86.0 + Double(endIdx)) - Double(wIdx) * 0.6)
                    }
                }
            }
        }

        // 3. First syllable all homophones fallback
        if let firstOptions = pairSyllables.first, let firstRawLen = pairLengths.first {
            for (oIdx, syl) in firstOptions.prefix(2).enumerated() {
                let chars = lookupExactWords(for: syl, limit: 60)
                for (cIdx, ch) in chars.enumerated() {
                    appendCandidate(ch, consumed: firstRawLen, score: 66.0 - Double(oIdx) * 4.0 - Double(cIdx) * 0.5)
                }
            }
        }

        let reranked = personalization.rank(collected, code: primaryCompact, fullConsumeCount: rawCompact.count)
        let withEmojis = Self.injectEmojiSuggestions(
            into: reranked,
            compactCode: primaryCompact,
            fullConsumeCount: rawCompact.count
        )
        return PinyinQueryResult(
            segmentedDisplay: deliberateMixedCase ? rawLetters : display,
            candidates: Array(withEmojis.prefix(limit)),
            t9Syllables: []
        )
    }

    private static func shuangpinInitial(for ch: Character, scheme: PinyinScheme) -> String {
        switch ch {
        case "v": return "zh"
        case "i": return "ch"
        case "u": return "sh"
        default: return String(ch)
        }
    }

    private func decodeShuangpinPair(first: Character, second: Character, scheme: PinyinScheme) -> [String] {
        Self.decodeShuangpinPair(first: first, second: second, scheme: scheme, validSyllables: validSyllables)
    }

    private static func decodeShuangpinPair(
        first: Character,
        second: Character,
        scheme: PinyinScheme,
        validSyllables: Set<String>
    ) -> [String] {
        var results: [String] = []
        let pairStr = String([first, second])

        // 1. Zero-initial syllables (a/o/e families)
        switch scheme {
        case .flypy, .ziranma:
            let zeroMap: [String: String] = [
                "aa": "a", "ai": "ai", "an": "an", "ah": "ang", "ao": "ao",
                "ee": "e", "ei": "ei", "en": "en", "eg": "eng", "er": "er",
                "oo": "o", "ou": "ou"
            ]
            if let z = zeroMap[pairStr], validSyllables.contains(z) {
                results.append(z)
            }
            if scheme == .ziranma && first == "o" {
                for fin in Self.shuangpinFinals(for: second, scheme: scheme) where validSyllables.contains(fin) && !results.contains(fin) {
                    results.append(fin)
                }
            }
        case .mspy, .sogou:
            if first == "o" {
                for fin in Self.shuangpinFinals(for: second, scheme: scheme) where validSyllables.contains(fin) && !results.contains(fin) {
                    results.append(fin)
                }
            }
            let directZero: [String: String] = [
                "aa": "a", "ai": "ai", "an": "an", "ao": "ao",
                "ee": "e", "ei": "ei", "en": "en", "er": "er",
                "oo": "o", "ou": "ou"
            ]
            if let z = directZero[pairStr], validSyllables.contains(z), !results.contains(z) {
                results.append(z)
            }
        case .quanpin:
            break
        }

        // 2. Initial + Final combination
        let initial = Self.shuangpinInitial(for: first, scheme: scheme)
        if first != "a" && first != "e" && first != "o" {
            for fin in Self.shuangpinFinals(for: second, scheme: scheme) {
                let candidate = initial + fin
                if validSyllables.contains(candidate) && !results.contains(candidate) {
                    results.append(candidate)
                } else if fin == "ve", (initial == "j" || initial == "q" || initial == "x" || initial == "y") {
                    let jqxy = initial + "ue"
                    if validSyllables.contains(jqxy) && !results.contains(jqxy) {
                        results.append(jqxy)
                    }
                } else if fin == "v", (initial == "j" || initial == "q" || initial == "x" || initial == "y") {
                    let jqxy = initial + "u"
                    if validSyllables.contains(jqxy) && !results.contains(jqxy) {
                        results.append(jqxy)
                    }
                }
            }
        }
        return results
    }

    private static func shuangpinFinals(for key: Character, scheme: PinyinScheme) -> [String] {
        switch scheme {
        case .flypy:
            switch key {
            case "q": return ["iu"]
            case "w": return ["ei"]
            case "e": return ["e"]
            case "r": return ["uan"]
            case "t": return ["ue", "ve"]
            case "y": return ["un"]
            case "u": return ["u"]
            case "i": return ["i"]
            case "o": return ["uo", "o"]
            case "p": return ["ie"]
            case "a": return ["a"]
            case "s": return ["ong", "iong"]
            case "d": return ["ai"]
            case "f": return ["en"]
            case "g": return ["eng"]
            case "h": return ["ang"]
            case "j": return ["an"]
            case "k": return ["ing", "uai"]
            case "l": return ["iang", "uang"]
            case "z": return ["ou"]
            case "x": return ["ia", "ua"]
            case "c": return ["ao"]
            case "v": return ["ui", "v"]
            case "b": return ["in"]
            case "n": return ["iao"]
            case "m": return ["ian"]
            default: return []
            }
        case .ziranma:
            switch key {
            case "q": return ["iu"]
            case "w": return ["ia", "ua"]
            case "e": return ["e"]
            case "r": return ["uan", "er"]
            case "t": return ["ue", "ve"]
            case "y": return ["ing", "uai"]
            case "u": return ["u"]
            case "i": return ["i"]
            case "o": return ["uo", "o"]
            case "p": return ["un"]
            case "a": return ["a"]
            case "s": return ["ong", "iong"]
            case "d": return ["iang", "uang"]
            case "f": return ["en"]
            case "g": return ["eng"]
            case "h": return ["ang"]
            case "j": return ["an"]
            case "k": return ["ao"]
            case "l": return ["ai"]
            case "z": return ["ei"]
            case "x": return ["ie"]
            case "c": return ["iao"]
            case "v": return ["ui", "v"]
            case "b": return ["ou"]
            case "n": return ["in"]
            case "m": return ["ian"]
            default: return []
            }
        case .mspy, .sogou:
            switch key {
            case "q": return ["iu"]
            case "w": return ["ia", "ua"]
            case "e": return ["e"]
            case "r": return ["uan", "er"]
            case "t": return ["ue", "ve"]
            case "y": return ["ing", "uai", "v"] // mobile 26-key maps ing onto y alongside uai/v
            case "u": return ["u"]
            case "i": return ["i"]
            case "o": return ["uo", "o"]
            case "p": return ["un"]
            case "a": return ["a"]
            case "s": return ["ong", "iong"]
            case "d": return ["iang", "uang"]
            case "f": return ["en"]
            case "g": return ["eng"]
            case "h": return ["ang"]
            case "j": return ["an"]
            case "k": return ["ao"]
            case "l": return ["ai"]
            case "z": return ["ei"]
            case "x": return ["ie"]
            case "c": return ["iao"]
            case "v": return ["ui", "ve"]
            case "b": return ["ou"]
            case "n": return ["in"]
            case "m": return ["ian"]
            default: return []
            }
        case .quanpin:
            return []
        }
    }

    // MARK: - T9 (9-Key) Query

    public func queryT9(
        digits rawDigits: String,
        selectedSyllable: String? = nil,
        prevText: String = "",
        limit: Int = 80,
        dictionaryOnly: Bool = false
    ) -> PinyinQueryResult {
        ensureLoaded()

        let digits = rawDigits.filter { $0 >= "2" && $0 <= "9" }
        guard !digits.isEmpty else {
            return PinyinQueryResult(segmentedDisplay: "", candidates: [], t9Syllables: [])
        }

        let personalization = QueryPersonalization(store: dictionaryOnly ? nil : learning, code: digits, prevText: prevText)
        // 1. Collect candidate leading syllables matching prefixes of the digit stream
        var matchedSyllables: [String] = []
        var seenSyl = Set<String>()
        let maxPrefixLen = min(6, digits.count)
        for len in stride(from: maxPrefixLen, through: 1, by: -1) {
            let sub = String(digits.prefix(len))
            if let syls = t9SyllableMap[sub] {
                for s in syls where seenSyl.insert(s).inserted {
                    matchedSyllables.append(s)
                }
            }
        }

        var collected: [LocalCandidate] = []
        var seenText = Set<String>()

        func appendCandidate(_ text: String, consumed: Int, score: Double, personal: Bool = false) {
            guard !text.isEmpty, seenText.insert(text).inserted else { return }
            collected.append(LocalCandidate(text: text, consumedCount: consumed, baseScore: score, isPersonal: personal))
        }

        // If the user tapped a specific syllable on the T9 left rail, prioritize it
        let fullBuckets = lookupT9Buckets(for: digits, limit: 10, maxWordsPerCode: 6)
        if let pinned = selectedSyllable, !pinned.isEmpty {
            let pinLen = min(digits.count, pinned.count)
            // Exact multi-word codes starting with this syllable
            for bucket in fullBuckets where bucket.compactPinyin.hasPrefix(pinned) {
                for (idx, m) in bucket.entries.prefix(6).enumerated() {
                    appendCandidate(m.word, consumed: digits.count, score: 125.0 - Double(idx))
                }
            }
            let chars = lookupExactWords(for: pinned, limit: 16)
            for (idx, ch) in chars.enumerated() {
                appendCandidate(ch, consumed: pinLen, score: 112.0 - Double(idx) * 1.1)
            }
        }

        // 2. Direct full T9 multi-char word hits (e.g. 64426 -> nihao -> 你好)
        for (cIdx, bucket) in fullBuckets.enumerated() {
            let code = bucket.compactPinyin
            for (idx, item) in personalization.terms(code).prefix(3).enumerated() {
                appendCandidate(item.term, consumed: digits.count, score: 122.0 - Double(idx), personal: true)
            }
            for (idx, m) in bucket.entries.prefix(6).enumerated() {
                appendCandidate(m.word, consumed: digits.count, score: 110.0 - Double(cIdx) * 2.0 - Double(idx) * 1.2)
            }
        }

        // 3. Prefix multi-char T9 word hits (for longer digit streams)
        if digits.count >= 4 {
            for len in stride(from: digits.count - 1, through: 3, by: -1) {
                let sub = String(digits.prefix(len))
                let subBuckets = lookupT9Buckets(for: sub, limit: 3, maxWordsPerCode: 4)
                for bucket in subBuckets {
                    for (idx, m) in bucket.entries.enumerated() {
                        appendCandidate(m.word, consumed: len, score: 85.0 + Double(len) - Double(idx) * 1.5)
                    }
                }
            }
        }

        // 4. Single-character candidates from top matched leading syllables
        for (sIdx, syl) in matchedSyllables.prefix(6).enumerated() {
            let chars = lookupExactWords(for: syl, limit: 8)
            for (cIdx, ch) in chars.enumerated() {
                appendCandidate(ch, consumed: syl.count, score: 75.0 - Double(sIdx) * 3.0 - Double(cIdx) * 1.1)
            }
        }

        let topDisplay = selectedSyllable ?? matchedSyllables.first ?? digits
        let reranked = personalization.rank(collected, code: topDisplay, fullConsumeCount: digits.count)
        let withEmojis = Self.injectEmojiSuggestions(
            into: reranked,
            compactCode: topDisplay,
            fullConsumeCount: digits.count
        )
        return PinyinQueryResult(
            segmentedDisplay: selectedSyllable != nil ? "\(selectedSyllable!) (\(digits))" : digits,
            candidates: Array(withEmojis.prefix(limit)),
            t9Syllables: Array(matchedSyllables.prefix(8))
        )
    }

    // MARK: - Contextual Next-Word Prediction (Native iOS-style 联想候选)

    private static let curatedNextWords: [String: [String]] = [
        // 2-char conversational contexts
        "今天": ["天气", "晚上", "早上", "去", "真", "有", "也", "不"],
        "明天": ["见", "去", "有", "再", "早上", "晚上", "一起"],
        "昨天": ["晚上", "去", "已经", "刚", "还"],
        "现在": ["就", "在", "去", "可以", "已经", "有", "还", "有点"],
        "已经": ["好了", "可以", "开始", "完成", "发", "收到", "在", "很"],
        "应该": ["可以", "没问题", "会", "是", "不", "还"],
        "可以": ["呀", "的", "吗", "啊", "先", "直接", "一起"],
        "不要": ["紧", "说", "去", "怕", "忘记", "太", "这样"],
        "没有": ["啊", "问题", "办法", "收到", "关系", "时间", "看到"],
        "不是": ["的", "吧", "很", "说", "吗", "这个"],
        "真的": ["吗", "假的", "很", "好", "太", "非常", "不错"],
        "喜欢": ["你", "的", "这", "吃", "看", "吗"],
        "觉得": ["很", "还行", "可以", "不错", "挺", "怎么样", "有点"],
        "知道": ["了", "吗", "呀", "的", "怎么", "哪里"],
        "希望": ["能", "可以", "大家", "一切", "明天"],
        "需要": ["的", "我", "先", "再", "什么", "帮忙"],
        "谢谢": ["你", "啦", "大家", "老板", "关心"],
        "你好": ["呀", "吗", "啊", "请问"],
        "好的": ["呀", "没问题", "谢谢", "收到", "那", "我"],
        "不好": ["意思", "看", "吃", "说", "吧"],
        "怎么": ["样", "了", "办", "说", "会", "回事", "这么"],
        "什么": ["时候", "意思", "情况", "问题", "鬼", "东西"],
        "一起": ["去", "吃", "看", "玩", "吧", "聊"],
        "一下": ["吧", "啊", "哦", "再", "看看", "就行"],
        "非常": ["好", "感谢", "不错", "棒", "喜欢", "方便"],
        "特别": ["好", "棒", "喜欢", "方便", "快", "多"],
        "其实": ["我", "还", "可以", "就是", "也", "没"],
        "但是": ["我", "感觉", "还是", "有点", "现在"],
        "如果": ["有", "可以", "需要", "没问题", "不行"],
        "因为": ["我", "这个", "之前", "现在", "太"],
        "所以": ["我", "就", "还是", "先", "才"],
        "我们": ["一起", "先", "可以", "再", "去", "也"],
        "你们": ["那边", "可以", "先", "什么时候", "也"],
        "他们": ["也", "已经", "说", "都", "在"],
        "这个": ["可以", "不错", "问题", "版本", "功能", "方案"],
        "那个": ["时候", "地方", "可以", "我", "也"],
        "最近": ["怎么样", "忙", "有点", "在", "还好"],
        "准备": ["好了", "去", "开始", "一下", "做"],
        "开始": ["了", "吧", "工作", "测试", "之前"],
        "完成": ["了", "之后", "再", "啦"],
        "收到": ["了", "谢谢", "马上", "啦"],
        "马上": ["就", "好", "发", "过去", "到", "看"],
        "回头": ["见", "再说", "聊", "发你"],
        "晚上": ["好", "见", "吃什么", "有空", "一起"],
        "早上": ["好", "起来", "去", "见"],
        "下午": ["好", "见", "有空", "开会", "去"],
        // 1-char high-frequency conversational contexts
        "你": ["好", "们", "的", "说", "看", "在", "有", "先"],
        "我": ["们", "的", "也", "觉得", "想", "要", "在", "先"],
        "他": ["们", "的", "说", "也", "在", "已经", "还"],
        "她": ["的", "说", "也", "在", "很", "们"],
        "这": ["个", "里", "样", "次", "边", "么", "种"],
        "那": ["个", "里", "样", "边", "就", "我", "么"],
        "好": ["的", "呀", "吧", "啊", "像", "看", "吃", "了"],
        "不": ["是", "要", "会", "知道", "错", "用", "行", "好"],
        "没": ["有", "事", "关系", "问题", "办法", "看到", "收到"],
        "很": ["好", "快", "多", "不错", "棒", "方便", "开心"],
        "太": ["好了", "棒了", "快了", "强了", "多", "晚了"],
        "真": ["的", "好", "棒", "快", "不错", "厉害"],
        "都": ["可以", "是", "有", "好", "在", "没问题"],
        "也": ["可以", "是", "好", "行", "不错", "有"],
        "就": ["是", "好", "行", "这样", "可以", "在"],
        "在": ["哪", "家", "公司", "忙", "吗", "这里"],
        "去": ["哪", "看", "吃", "一下", "吧", "了"],
        "来": ["了", "吧", "看", "一下", "不及"],
        "看": ["看", "一下", "起来", "到", "完了", "不见"],
        "听": ["见", "说", "歌", "懂", "起来", "了"],
        "说": ["的", "一下", "实话", "不定", "了", "吗"],
        "想": ["要", "去", "吃", "看", "问", "一下"],
        "要": ["不要", "不", "去", "的", "先", "吗"],
        "会": ["不会", "的", "更好", "比较", "有点"],
        "能": ["不能", "够", "用", "看", "直接"],
        "发": ["给", "我", "你", "一下", "布", "现"],
        "给": ["我", "你", "大家", "他", "一下"],
        "谢": ["谢", "啦"],
        "对": ["不起", "啊", "的", "了", "呀"],
        "请": ["问", "稍等", "看", "确认"],
        "欢": ["迎", "乐"],
        "开": ["心", "始", "发", "会", "门", "车"],
        "中": ["国", "文", "心", "间", "午"],
        "大": ["家", "概", "小", "部分", "佬"],
        "小": ["时", "伙伴", "问题", "心", "米"],
        "多": ["少", "久", "谢", "一点", "了"],
        "早": ["安", "上好", "点", "就"],
        "晚": ["安", "上好", "点", "上"],
        "吃": ["饭", "了吗", "什么", "完", "好"],
        "喝": ["水", "咖啡", "奶茶", "茶", "酒"],
        "睡": ["觉", "了吗", "着", "醒"]
    ]

    public func predictNextWords(after context: String, limit: Int = 14) -> [String] {
        ensureLoaded()
        guard limit > 0 else { return [] }

        let cjkChars = LocalLearningStore.trailingHan(context, maxLength: 12)
        guard !cjkChars.isEmpty else { return [] }

        let tail2: String? = cjkChars.count >= 2 ? String(cjkChars.suffix(2)) : nil
        let tail1 = String(cjkChars.suffix(1))

        var results: [String] = []
        var seen = Set<String>()

        func appendIfValid(_ term: String, matchedPrev: String? = nil) {
            guard !term.isEmpty,
                  term != tail1,
                  term != tail2,
                  results.count < limit,
                  !learning.isBlocked(text: term),
                  !learning.isContextBlocked(prevText: cjkChars, text: term),
                  (matchedPrev == nil || !learning.isContextBlocked(prevText: matchedPrev!, text: term)),
                  seen.insert(term).inserted else { return }
            results.append(term)
        }

        // Personal continuations prefer the longest uninterrupted context (up to 12 CJK chars).
        for term in learning.topNextTerms(after: context, limit: limit + 2) {
            appendIfValid(term)
        }

        // b) Curated high-frequency conversational continuations (2-char context first, then 1-char)
        if let t2 = tail2, let list = Self.curatedNextWords[t2] {
            for term in list {
                appendIfValid(term, matchedPrev: t2)
            }
        }
        if let list = Self.curatedNextWords[tail1] {
            for term in list {
                appendIfValid(term, matchedPrev: tail1)
            }
        }

        // c) Lightweight dictionary continuation index (lazily built on binaryStore path)
        ensureContinuationsBuilt()
        if let t2 = tail2, let list = nextWordContinuationMap[t2] {
            for term in list {
                appendIfValid(term, matchedPrev: t2)
            }
        }
        if let list = nextWordContinuationMap[tail1] {
            for term in list {
                appendIfValid(term, matchedPrev: tail1)
            }
        }

        return results
    }

    // MARK: - Syllable Segmentation & Composition

    public func segment(_ input: String, allowFuzzy: Bool = true) -> [String] {
        let mask = Self.ruleMask(for: allowFuzzy ? .default : .disabled)
        return segment(input, fuzzyMask: mask)
    }

    public func segment(_ input: String, fuzzyOptions: FuzzyPinyinOptions) -> [String] {
        segment(input, fuzzyMask: Self.ruleMask(for: fuzzyOptions))
    }

    private func segment(_ input: String, fuzzyMask: FuzzyRuleMask) -> [String] {
        var result: [String] = []
        for chunk in input.split(separator: "'", omittingEmptySubsequences: true) {
            result.append(contentsOf: segmentContinuous(String(chunk), fuzzyMask: fuzzyMask))
        }
        return result
    }

    private func segmentContinuous(_ text: String, fuzzyMask: FuzzyRuleMask) -> [String] {
        let chars = Array(text)
        let n = chars.count
        guard n > 0 else { return [] }

        // Dynamic programming maximizing valid/fuzzy syllables & preferring fewer longer syllables
        var dpScore = Array(repeating: Int.min / 4, count: n + 1)
        var dpPrev = Array(repeating: -1, count: n + 1)
        dpScore[0] = 0

        for i in 0..<n where dpScore[i] > Int.min / 8 {
            let maxLen = min(6, n - i)
            var matchedAny = false
            for len in 1...maxLen {
                let slice = String(chars[i..<(i + len)])
                if validSyllables.contains(slice) {
                    matchedAny = true
                    // Strongly prefer fewer, longer valid syllables (e.g. "hao" over "ha"+"o")
                    let bonus = len * len * 10 - 15
                    let nextScore = dpScore[i] + bonus
                    if nextScore > dpScore[i + len] {
                        dpScore[i + len] = nextScore
                        dpPrev[i + len] = i
                    }
                } else if !fuzzyMask.isEmpty && !fuzzyAlternatives(for: slice, mask: fuzzyMask).isEmpty {
                    matchedAny = true
                    // Fuzzy/typo syllable (e.g. "tin" -> "ting", "don" -> "dong") beats breaking into "ti"+"n"
                    let bonus = len * len * 10 - 24
                    let nextScore = dpScore[i] + bonus
                    if nextScore > dpScore[i + len] {
                        dpScore[i + len] = nextScore
                        dpPrev[i + len] = i
                    }
                } else if i + len == n && syllablePrefixMap[slice] != nil {
                    matchedAny = true
                    let nextScore = dpScore[i] + len * len * 5 - 12
                    if nextScore > dpScore[i + len] {
                        dpScore[i + len] = nextScore
                        dpPrev[i + len] = i
                    }
                }
            }
            if !matchedAny {
                let nextScore = dpScore[i] - 40
                if nextScore > dpScore[i + 1] {
                    dpScore[i + 1] = nextScore
                    dpPrev[i + 1] = i
                }
            }
        }

        var parts: [String] = []
        var cur = n
        while cur > 0 {
            let prev = dpPrev[cur]
            if prev < 0 { break }
            parts.append(String(chars[prev..<cur]))
            cur = prev
        }
        return parts.reversed()
    }

    /// Matches pure-initial (e.g. ["w","z","m","z","d"] -> "我怎么知道") or mixed full+initial spans
    /// (e.g. ["ni","h"] -> "你好", ["jin","t"] -> "今天", ["wo","z","m"] -> "我怎么") in frequency order.
    private func mixedMatches(for spanSegs: [String], maxWords: Int = 16) -> [String] {
        guard spanSegs.count >= 2 && spanSegs.count <= 5 else { return [] }
        if let store = binaryStore {
            return store.lookupMixedInitials(segments: spanSegs, limit: maxWords).map(\.word)
        }

        let abbr = String(spanSegs.compactMap { $0.first })
        guard abbr.count == spanSegs.count else { return [] }

        if spanSegs.allSatisfy({ $0.count == 1 }) {
            return Array((initialsMap[abbr] ?? []).prefix(maxWords))
        }

        guard let spacedKeys = initialsPinyinKeys[abbr] else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for spaced in spacedKeys {
            let parts = spaced.split(separator: " ")
            guard parts.count == spanSegs.count else { continue }
            var matched = true
            for k in 0..<parts.count {
                if !parts[k].hasPrefix(spanSegs[k]) {
                    matched = false
                    break
                }
            }
            guard matched else { continue }
            let compact = parts.joined()
            if let words = exactMap[compact] {
                for w in words.prefix(3) {
                    if seen.insert(w).inserted {
                        out.append(w)
                        if out.count >= maxWords { return out }
                    }
                }
            }
        }
        return out
    }

    /// Computes a strictly non-positive cross-boundary Wanxiang collocation log-probability adjustment
    /// when appending `word` after `prevTail`. Because transition scores are <= 0, splitting a valid
    /// multi-character word into single characters can NEVER harvest extra positive transition bonuses,
    /// while true Wanxiang collocations (0.0 .. -1.8) strongly beat mismatched homophones (-4.2).
    private func collocationTransitionScore(
        prevTail: [Character],
        wordChars: [Character],
        store: BinaryDictStore
    ) -> Double {
        guard !prevTail.isEmpty, !wordChars.isEmpty else { return 0.0 }
        let pLen = prevTail.count
        let cLen = wordChars.count

        let missPenalty = -4.2
        var bestScore = missPenalty

        @inline(__always)
        func considerWindow(_ pTake: Int, _ cTake: Int, floorScore: Double, ceilingScore: Double) {
            guard pLen >= pTake, cLen >= cTake else { return }
            var chars: [Character] = []
            chars.reserveCapacity(pTake + cTake)
            chars.append(contentsOf: prevTail[(pLen - pTake)..<pLen])
            chars.append(contentsOf: wordChars[0..<cTake])
            if let raw = store.lookupBigramScore(text: String(chars)) {
                let norm = Double(raw) / 65535.0
                let score = floorScore + (ceilingScore - floorScore) * norm
                if score > bestScore {
                    bestScore = score
                }
            }
        }

        // 4-char cross-boundary windows (2+2, 3+1, 1+3): strongest collocation confirmation (up to 0.0)
        considerWindow(2, 2, floorScore: -1.6, ceilingScore: 0.0)
        considerWindow(3, 1, floorScore: -1.8, ceilingScore: -0.2)
        considerWindow(1, 3, floorScore: -1.8, ceilingScore: -0.2)

        // 3-char cross-boundary windows (2+1, 1+2): up to -0.5
        considerWindow(2, 1, floorScore: -2.2, ceilingScore: -0.5)
        considerWindow(1, 2, floorScore: -2.2, ceilingScore: -0.5)

        // 2-char cross-boundary window (1+1): up to -1.1
        considerWindow(1, 1, floorScore: -2.8, ceilingScore: -1.1)

        return bestScore
    }

    /// Top-K Beam DP sentence composer supporting full syllables, abbreviated initials, mixed pinyin,
    /// true `weightLog` unigram probabilities, and Wanxiang 2–4 char cross-boundary collocation scoring.
    private func composeSentences(segments: [String], maxResults: Int, personalization: QueryPersonalization) -> [String] {
        let n = segments.count
        guard n >= 2 else { return [] }

        if let store = binaryStore {
            return composeSentencesBinary(segments: segments, maxResults: maxResults, store: store, personalization: personalization)
        }

        let beamWidth = max(4, maxResults)
        var dp: [[(text: String, score: Double)]] = Array(repeating: [], count: n + 1)
        dp[0] = [("", 0.0)]

        for i in 0..<n where !dp[i].isEmpty {
            let maxSpan = min(5, n - i)
            for span in 1...maxSpan {
                let slice = Array(segments[i..<(i + span)])
                let compact = slice.joined()
                var spanOptions: [(word: String, gain: Double)] = []
                var seenSpan = Set<String>()

                func addOption(_ word: String, gain: Double) {
                    guard !word.isEmpty, seenSpan.insert(word).inserted else { return }
                    spanOptions.append((word, gain))
                }

                if let personal = personalization.terms(compact).first {
                    addOption(personal.term, gain: Double(span * span) * 15.0 + 22.0)
                }
                if let words = exactMap[compact] {
                    let rank = exactRank[compact] ?? 60000
                    let freqBonus = span == 1 ? 0.0 : max(0.0, 6.0 - log2(Double(rank) + 2.0) * 0.35)
                    for (idx, w) in words.prefix(span == 1 ? 2 : 3).enumerated() {
                        let gain = Double(span * span) * 13.0 + (span == 1 ? 2.0 : 12.0) + freqBonus - Double(idx) * 2.2
                        addOption(w, gain: gain)
                    }
                } else if span >= 2 {
                    let mixed = mixedMatches(for: slice, maxWords: 3)
                    for (idx, w) in mixed.enumerated() {
                        let gain = Double(span * span) * 11.0 + 9.0 - Double(idx) * 2.5
                        addOption(w, gain: gain)
                    }
                } else {
                    if let shortcode = Self.singleLetterShortcodes[compact] {
                        addOption(shortcode, gain: 3.5)
                    }
                    if let prefixSyl = syllablePrefixMap[compact]?.first,
                       let first = exactMap[prefixSyl]?.first {
                        addOption(first, gain: 1.0)
                    }
                }

                guard !spanOptions.isEmpty else { continue }
                var nextBucket = dp[i + span]
                for prefix in dp[i] {
                    for opt in spanOptions {
                        nextBucket.append((prefix.text + opt.word, prefix.score + opt.gain))
                    }
                }
                var bestByText: [String: Double] = [:]
                for item in nextBucket {
                    if let prev = bestByText[item.text] {
                        if item.score > prev { bestByText[item.text] = item.score }
                    } else {
                        bestByText[item.text] = item.score
                    }
                }
                dp[i + span] = bestByText
                    .map { (text: $0.key, score: $0.value) }
                    .sorted { $0.score > $1.score }
                    .prefix(beamWidth)
                    .map { $0 }
            }
        }

        return dp[n].prefix(maxResults).map(\.text)
    }

    private func composeSentencesBinary(
        segments: [String],
        maxResults: Int,
        store: BinaryDictStore,
        personalization: QueryPersonalization
    ) -> [String] {
        let n = segments.count
        let useBigram = bigramEnabled && store.hasBigram
        let beamWidth = max(10, maxResults * 2)
        // Log2 corpus normalizer (~2^28.5 tokens) so single-char & multi-char words share
        // a true negative log-probability scale where common multi-char words naturally beat
        // disconnected single chars, while two common 2-char words beat a rare 4-char word.
        let logCorpusBase = 28.5

        struct BeamState {
            let text: String
            let tailChars: [Character] // trailing up to 3 chars for O(1) boundary collocation checks
            let score: Double
        }

        var dp: [[BeamState]] = Array(repeating: [], count: n + 1)
        dp[0] = [BeamState(text: "", tailChars: [], score: 0.0)]

        for i in 0..<n where !dp[i].isEmpty {
            let maxSpan = min(5, n - i)
            for span in 1...maxSpan {
                let slice = Array(segments[i..<(i + span)])
                let compact = slice.joined()
                var spanOptions: [(word: String, chars: [Character], unigramScore: Double)] = []
                var seenSpan = Set<String>()

                func addOption(_ word: String, unigramScore: Double) {
                    guard !word.isEmpty, seenSpan.insert(word).inserted else { return }
                    spanOptions.append((word, Array(word), unigramScore))
                }

                // 1. Personal synced / learned term (strong boost)
                if let personal = personalization.terms(compact).first {
                    addOption(personal.term, unigramScore: -2.0 + Double(span) * 0.6)
                }

                // 2. Exact dictionary lookup with true weightLog
                let optCap = span == 1 ? 6 : (span == 2 ? 5 : 4)
                let exactMatches = store.lookupExact(compactPinyin: compact, limit: optCap)
                if !exactMatches.isEmpty {
                    // Mild multi-char cohesion bonus (linear, never quadratic)
                    let cohesionBonus: Double = span >= 2 ? (1.5 + Double(span - 2) * 0.45) : 0.0
                    for m in exactMatches {
                        let log2W = Double(m.weightLog) / 1024.0
                        let logP = (log2W - logCorpusBase) + cohesionBonus
                        addOption(m.word, unigramScore: logP)
                    }
                } else if span >= 2 {
                    // Mixed full + initial match (e.g. "wozmzd" / "jint")
                    let mixed = store.lookupMixedInitials(segments: slice, limit: 3)
                    for m in mixed {
                        let log2W = Double(m.weightLog) / 1024.0
                        let logP = (log2W - logCorpusBase) + 0.4
                        addOption(m.word, unigramScore: logP)
                    }
                } else {
                    // Incomplete single-syllable fallback
                    if let shortcode = Self.singleLetterShortcodes[compact] {
                        addOption(shortcode, unigramScore: -16.0)
                    }
                    if let prefixSyl = syllablePrefixMap[compact]?.first,
                       let first = store.lookupExact(compactPinyin: prefixSyl, limit: 1).first {
                        let log2W = Double(first.weightLog) / 1024.0
                        addOption(first.word, unigramScore: (log2W - logCorpusBase) - 4.0)
                    }
                }

                guard !spanOptions.isEmpty else { continue }

                var bestByText: [String: BeamState] = [:]
                bestByText.reserveCapacity(dp[i + span].count + dp[i].count * spanOptions.count)
                for existing in dp[i + span] {
                    bestByText[existing.text] = existing
                }

                for state in dp[i] {
                    for opt in spanOptions {
                        let transition: Double
                        if useBigram && !state.tailChars.isEmpty {
                            transition = collocationTransitionScore(
                                prevTail: state.tailChars,
                                wordChars: opt.chars,
                                store: store
                            )
                        } else {
                            transition = 0.0
                        }
                        let nextScore = state.score + opt.unigramScore + transition
                        let nextText = state.text + opt.word
                        if let prevBest = bestByText[nextText], prevBest.score >= nextScore {
                            continue
                        }
                        var nextTail: [Character]
                        if opt.chars.count >= 3 {
                            nextTail = Array(opt.chars.suffix(3))
                        } else {
                            nextTail = state.tailChars + opt.chars
                            if nextTail.count > 3 {
                                nextTail = Array(nextTail.suffix(3))
                            }
                        }
                        bestByText[nextText] = BeamState(text: nextText, tailChars: nextTail, score: nextScore)
                    }
                }

                dp[i + span] = bestByText.values
                    .sorted { $0.score > $1.score }
                    .prefix(beamWidth)
                    .map { $0 }
            }
        }

        return dp[n].prefix(maxResults).map(\.text)
    }

    // MARK: - Emoji Suggestions

    private static let wordToEmojis: [String: [String]] = [
        // Countries & Regions
        "中国": ["🇨🇳"], "中华": ["🇨🇳"], "祖国": ["🇨🇳"], "国旗": ["🇨🇳", "🇺🇸", "🇬🇧"],
        "美国": ["🇺🇸"], "美利坚": ["🇺🇸"],
        "英国": ["🇬🇧"], "日本": ["🇯🇵"], "韩国": ["🇰🇷"], "法国": ["🇫🇷"],
        "德国": ["🇩🇪"], "加拿大": ["🇨🇦"], "澳大利亚": ["🇦🇺"], "澳洲": ["🇦🇺"],
        "俄罗斯": ["🇷🇺"], "俄国": ["🇷🇺"], "意大利": ["🇮🇹"], "西班牙": ["🇪🇸"],
        "新加坡": ["🇸🇬"], "台湾": ["🇹🇼"], "香港": ["🇭🇰"], "澳门": ["🇲🇴"],
        "瑞士": ["🇨🇭"], "泰国": ["🇹🇭"], "越南": ["🇻🇳"], "印度": ["🇮🇳"],
        "巴西": ["🇧🇷"], "荷兰": ["🇳🇱"], "瑞典": ["🇸🇪"], "挪威": ["🇳🇴"],
        "新西兰": ["🇳🇿"], "欧盟": ["🇪🇺"], "朝鲜": ["🇰🇵"], "墨西哥": ["🇲🇽"],
        "土耳其": ["🇹🇷"], "乌克兰": ["🇺🇦"], "以色列": ["🇮🇱"], "马来西亚": ["🇲🇾"],
        // Emotions & Expressions
        "哈哈": ["😂", "🤣"], "哈哈哈": ["😂", "🤣"], "笑死": ["🤣", "😂"], "笑哭": ["😂", "🤣"],
        "搞笑": ["😂", "🤡"], "笑": ["😄", "😊"], "微笑": ["😊", "🙂"], "开心": ["😄", "🥳"],
        "快乐": ["😄", "🎉"], "高兴": ["😁", "😊"], "大笑": ["😄", "😂"],
        "哭": ["😭", "😢"], "大哭": ["😭"], "难过": ["😢", "😔"], "伤心": ["😢", "💔"],
        "委屈": ["🥺", "😢"], "可怜": ["🥺"], "生气": ["😠", "😡"], "愤怒": ["😡", "💢"],
        "气死": ["😡", "😤"], "无语": ["😑", "🙃", "😅"], "流汗": ["😅", "😓"], "汗": ["😅"],
        "尴尬": ["😅", "😬"], "害羞": ["😳", "🥰"], "脸红": ["😳", "😊"],
        "爱": ["❤️", "😍"], "爱你": ["❤️", "🥰", "😘"], "喜欢": ["🥰", "😍", "❤️"],
        "心动": ["💓", "😍"], "爱心": ["❤️", "💕"], "比心": ["🫶", "❤️"], "心碎": ["💔"],
        "亲亲": ["😘", "😗"], "么么哒": ["😘"], "酷": ["😎"], "帅": ["😎", "✨"],
        "震惊": ["😱", "😮"], "惊讶": ["😮", "😲"], "吓死": ["😱"],
        "思考": ["🤔"], "想想": ["🤔"], "疑惑": ["🤨", "🤔"],
        "睡觉": ["😴", "💤"], "困": ["😪", "😴"], "晚安": ["🌙", "😴"], "早安": ["☀️", "🌅"],
        "生病": ["🤒", "😷"], "发烧": ["🤒"], "感冒": ["🤧", "😷"], "口罩": ["😷"],
        "吐": ["🤮", "🤢"], "吃瓜": ["🍉"], "捂脸": ["🤦"], "摊手": ["🤷"],
        "得意": ["😏"], "哼": ["😤"], "眨眼": ["😉"], "流口水": ["🤤"], "馋": ["🤤"],
        "嘘": ["🤫"], "小丑": ["🤡"], "鬼": ["👻"], "骷髅": ["💀"], "外星人": ["👽"],
        "机器人": ["🤖"], "便便": ["💩"], "拜拜": ["👋"], "再见": ["👋"], "你好": ["👋", "😊"],
        "加油": ["💪", "🔥"], "冲": ["🚀", "🔥"], "努力": ["💪"],
        // Gestures & Symbols
        "赞": ["👍"], "点赞": ["👍"], "太棒了": ["👍", "👏"], "棒": ["👍", "✨"],
        "厉害": ["👍", "🔥"], "牛": ["🐮", "👍", "🔥"], "牛逼": ["👍", "🔥"],
        "踩": ["👎"], "好的": ["👌", "👍"], "可以": ["👌"], "行": ["👌"],
        "鼓掌": ["👏"], "掌声": ["👏"], "握手": ["🤝"], "合作": ["🤝"],
        "谢谢": ["🙏", "😊"], "感谢": ["🙏", "💐"], "拜托": ["🙏", "🥺"], "祈祷": ["🙏"],
        "胜利": ["✌️", "🏆"], "拳头": ["✊"], "肌肉": ["💪"], "眼睛": ["👀"], "看": ["👀"],
        "对": ["✅"], "正确": ["✅"], "完成": ["✅"], "错": ["❌"], "禁止": ["🚫"],
        "注意": ["⚠️"], "警告": ["⚠️"], "问号": ["❓"], "感叹号": ["❗"],
        "满分": ["💯"], "星星": ["⭐", "✨"], "闪光": ["✨"], "火": ["🔥"], "热": ["🔥", "🥵"],
        "冷": ["🥶", "❄️"], "闪电": ["⚡"], "音乐": ["🎵", "🎶"], "唱歌": ["🎤", "🎵"],
        // Animals & Nature
        "猫": ["🐱", "🐈"], "猫咪": ["🐱", "🐾"], "小猫": ["🐱"], "猫娘": ["🐱", "✨"],
        "狗": ["🐶", "🐕"], "狗狗": ["🐶"], "小狗": ["🐶"], "猪": ["🐷"], "兔子": ["🐰"],
        "熊猫": ["🐼"], "熊": ["🐻"], "龙": ["🐉", "🐲"], "鱼": ["🐟", "🐠"], "摸鱼": ["🐟", "🐠"],
        "鸡": ["🐔"], "老虎": ["🐯"], "虎": ["🐯"], "蛇": ["🐍"], "马": ["🐴"],
        "羊": ["🐑"], "猴子": ["🐵"], "狐狸": ["🦊"], "企鹅": ["🐧"], "青蛙": ["🐸"],
        "蝴蝶": ["🦋"], "蜜蜂": ["🐝"], "乌龟": ["🐢"], "鲸鱼": ["🐳"], "海豚": ["🐬"],
        "花": ["🌸", "🌹"], "玫瑰": ["🌹"], "樱花": ["🌸"], "向日葵": ["🌻"], "花束": ["💐"],
        "树": ["🌲", "🌳"], "草": ["🌿", "🌱"], "四叶草": ["🍀"], "幸运": ["🍀", "✨"],
        "太阳": ["☀️"], "晴天": ["☀️"], "月亮": ["🌙"], "下雨": ["🌧️", "☔"], "雨": ["🌧️", "☔"],
        "下雪": ["❄️", "⛄"], "雪": ["❄️"], "彩虹": ["🌈"], "云": ["☁️"], "风": ["💨"],
        // Food & Drink
        "吃饭": ["🍚", "🥢"], "米饭": ["🍚"], "面": ["🍜"], "拉面": ["🍜"], "火锅": ["🍲"],
        "烧烤": ["🍢", "🍖"], "肉": ["🍖", "🥩"], "汉堡": ["🍔"], "披萨": ["🍕"], "薯条": ["🍟"],
        "寿司": ["🍣"], "饺子": ["🥟"], "包子": ["🥟"], "面包": ["🍞", "🥐"],
        "蛋糕": ["🎂", "🍰"], "生日": ["🎂", "🎉"], "巧克力": ["🍫"], "冰淇淋": ["🍦"],
        "苹果": ["🍎"], "西瓜": ["🍉"], "草莓": ["🍓"], "葡萄": ["🍇"], "桃子": ["🍑"],
        "香蕉": ["🍌"], "橘子": ["🍊"], "柠檬": ["🍋"], "樱桃": ["🍒"],
        "咖啡": ["☕"], "奶茶": ["🧋"], "茶": ["🍵"], "啤酒": ["🍺", "🍻"], "喝酒": ["🍺", "🥂"],
        "红酒": ["🍷"], "干杯": ["🍻", "🥂"],
        // Life, Tech & Celebration
        "钱": ["💰", "💸"], "发财": ["💰", "🧧"], "暴富": ["💰", "🧧"], "红包": ["🧧"],
        "礼物": ["🎁"], "庆祝": ["🎉", "🎊"], "恭喜": ["🎉", "👏"], "气球": ["🎈"],
        "圣诞": ["🎄", "🎅"], "过年": ["🧧", "🏮"], "春节": ["🧧", "🏮"], "烟花": ["🎆"],
        "手机": ["📱"], "电脑": ["💻"], "键盘": ["⌨️"], "相机": ["📷"], "耳机": ["🎧"],
        "游戏": ["🎮"], "书": ["📚", "📖"], "学习": ["📚", "✏️"], "笔": ["✏️"],
        "时间": ["⏰"], "闹钟": ["⏰"], "日历": ["📅"], "邮件": ["📧"], "锁": ["🔒"],
        "密码": ["🔒", "🔑"], "钥匙": ["🔑"], "灯泡": ["💡"], "想法": ["💡"],
        "车": ["🚗"], "开车": ["🚗"], "飞机": ["✈️"], "旅游": ["✈️", "🏖️"], "高铁": ["🚄"],
        "火车": ["🚆"], "地铁": ["🚇"], "火箭": ["🚀"], "家": ["🏠"], "房子": ["🏠"],
        "医院": ["🏥"], "学校": ["🏫"], "地球": ["🌍"], "世界": ["🌍"],
        "足球": ["⚽"], "篮球": ["🏀"], "乒乓球": ["🏓"], "跑步": ["🏃"], "游泳": ["🏊"],
        "电影": ["🎬"], "冠军": ["🏆"], "金牌": ["🥇"], "药": ["💊"]
    ]

    private static let pinyinToEmojis: [String: [String]] = [
        "ok": ["👌", "✅"],
        "haha": ["😂", "🤣"],
        "hahaha": ["😂", "🤣"],
        "qaq": ["🥺", "😭"],
        "nb": ["👍", "🔥"],
        "niubi": ["👍", "🔥"],
        "666": ["👍", "🔥"]
    ]

    private static func injectEmojiSuggestions(
        into candidates: [LocalCandidate],
        compactCode: String,
        fullConsumeCount: Int
    ) -> [LocalCandidate] {
        guard ConfigStore.shared.config.enableEmojiSuggestions else { return candidates }
        var matched: [(emoji: String, consume: Int)] = []
        var seen = Set(candidates.map(\.text))

        for cand in candidates.prefix(3) {
            if let emojis = wordToEmojis[cand.text] {
                for emoji in emojis where seen.insert(emoji).inserted {
                    matched.append((emoji, cand.consumedCount))
                }
            }
        }

        if let direct = pinyinToEmojis[compactCode.lowercased()] {
            for emoji in direct where seen.insert(emoji).inserted {
                matched.append((emoji, fullConsumeCount))
            }
        }

        guard !matched.isEmpty else { return candidates }

        var result = candidates
        let insertIndex = min(1, result.count)
        let emojiCandidates = matched.prefix(3).map { item in
            LocalCandidate(text: item.emoji, consumedCount: item.consume, baseScore: 0, isPersonal: false)
        }
        result.insert(contentsOf: emojiCandidates, at: insertIndex)
        return result
    }

    // MARK: - Rapid Typing Typo Recovery

    private static let qwertyNeighbors: [Character: [Character]] = [
        "q": ["w", "a"], "w": ["q", "e", "a", "s"], "e": ["w", "r", "s", "d"],
        "r": ["e", "t", "d", "f"], "t": ["r", "y", "f", "g"], "y": ["t", "u", "g", "h"],
        "u": ["y", "i", "h", "j"], "i": ["u", "o", "j", "k"], "o": ["i", "p", "k", "l"],
        "p": ["o", "l"],
        "a": ["q", "w", "s", "z"], "s": ["a", "w", "e", "d", "z", "x"], "d": ["s", "e", "r", "f", "x", "c"],
        "f": ["d", "r", "t", "g", "c", "v"], "g": ["f", "t", "y", "h", "v", "b"], "h": ["g", "y", "u", "j", "b", "n"],
        "j": ["h", "u", "i", "k", "n", "m"], "k": ["j", "i", "o", "l", "m"], "l": ["k", "o", "p"],
        "z": ["a", "s", "x"], "x": ["z", "s", "d", "c"], "c": ["x", "d", "f", "v"],
        "v": ["c", "f", "g", "b"], "b": ["v", "g", "h", "n"], "n": ["b", "h", "j", "m"], "m": ["n", "j", "k"]
    ]

    private static func typoVariants(for compact: String) -> [String] {
        let chars = Array(compact)
        var variants: [String] = []
        variants.reserveCapacity(chars.count * 4)

        // 1. Adjacent character transposition (e.g. "nihoa" -> "nihao", "jintain" -> "jintian")
        if chars.count >= 3 {
            for i in 0..<(chars.count - 1) where chars[i] != chars[i + 1] {
                var copy = chars
                copy.swapAt(i, i + 1)
                variants.append(String(copy))
            }
        }

        // 2. Single-key QWERTY neighbor substitution (e.g. "nihso" -> "nihao")
        for i in 0..<chars.count {
            guard let neighbors = qwertyNeighbors[chars[i]] else { continue }
            for nb in neighbors {
                var copy = chars
                copy[i] = nb
                variants.append(String(copy))
            }
        }

        return variants
    }
}
