import Foundation

/// In-memory projection of the original selections. Only observed full spellings
/// create paths. Each syllable and its initial lead to the same child node.
struct PersonalPinyinIndex {
    private struct Node {
        var edges: [String: [Int]] = [:]
        var words: [String: Double] = [:]
        var feedback: [String: Double] = [:]
    }

    private var nodes = [Node()]
    private var exact: [String: [String: Double]] = [:]
    private var readings: [String: Set<Int>] = [:]
    private var abbreviations: [String: [String: Double]] = [:]

    init() {}

    mutating func rebuild(_ scores: [String: [String: Double]]) {
        self = Self()
        for (code, words) in scores {
            for (text, score) in words {
                insert(code: code, text: text, score: score)
            }
        }
        for text in abbreviations.keys {
            linkAbbreviations(for: text)
        }
    }

    mutating func record(code: String, text: String, score: Double) {
        insert(code: code, text: text, score: score)
        linkAbbreviations(for: text)
    }

    private mutating func insert(code: String, text: String, score: Double) {
        let compact = Self.compact(code)
        guard !compact.isEmpty, score.isFinite else { return }
        exact[compact, default: [:]][text] = max(exact[compact]?[text] ?? score, score)
        guard Self.isHanWord(text) else { return }
        guard let parts = Self.segment(compact, count: text.unicodeScalars.count) else {
            if compact.utf8.count <= 36 {
                abbreviations[text, default: [:]][compact] = exact[compact]?[text]
            }
            return
        }
        var node = 0
        for part in parts {
            // A one-letter complete syllable (a, e, o) can also be an
            // initial. Keep its canonical edge separate from aliases.
            let key = "=" + part
            if let child = nodes[node].edges[key]?.first {
                node = child
            } else {
                let child = nodes.count
                nodes.append(Node())
                nodes[node].edges[key] = [child]
                nodes[node].edges[String(part.prefix(1)), default: []].append(child)
                node = child
            }
        }
        nodes[node].words[text] = exact[compact]?[text]
        readings[text, default: []].insert(node)
    }

    private mutating func linkAbbreviations(for text: String) {
        guard let variants = abbreviations[text], let known = readings[text] else { return }
        // A newly learned second pronunciation can invalidate earlier feedback.
        for node in known {
            nodes[node].feedback[text] = nil
        }
        for (code, score) in variants {
            let compatible = terminals(for: code).intersection(known)
            if compatible.count == 1, let node = compatible.first {
                nodes[node].feedback[text] = max(nodes[node].feedback[text] ?? score, score)
            }
        }
    }

    func matches(for code: String) -> [String: Double] {
        let compact = Self.compact(code)
        var result = exact[compact] ?? [:]
        for node in terminals(for: compact) {
            result.merge(nodes[node].words, uniquingKeysWith: max)
            result.merge(nodes[node].feedback, uniquingKeysWith: max)
        }
        return result
    }

    private func terminals(for code: String) -> Set<Int> {
        let n = code.utf8.count
        guard nodes.count > 1, (2...36).contains(n) else { return [] }
        let bytes = Array(code.utf8)
        var reached = Array(repeating: Set<Int>(), count: n + 1)
        reached[0].insert(0)
        for start in 0..<n where !reached[start].isEmpty {
            for end in (start + 1)...min(n, start + 6) {
                let part = String(decoding: bytes[start..<end], as: UTF8.self)
                let key = end == start + 1 ? part : "=" + part
                for node in reached[start] {
                    if let children = nodes[node].edges[key] {
                        reached[end].formUnion(children)
                    }
                }
            }
        }
        return reached[n]
    }

    private static func compact(_ code: String) -> String {
        code.lowercased().filter { $0 != " " && $0 != "'" }
    }

    static func initials(code: String, text: String) -> String? {
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = compact(code)
        guard isHanWord(word), let parts = segment(compact, count: word.unicodeScalars.count) else { return nil }
        return String(parts.compactMap(\.first))
    }

    /// Require exactly one complete syllable per character, even when a
    /// shorter segmentation exists (e.g. xi + an instead of xian).
    private static func segment(_ code: String, count: Int) -> [String]? {
        let n = code.utf8.count
        guard n > count, n <= count * 6 else { return nil }
        let bytes = Array(code.utf8)
        var paths: [Int: (parts: [String], penalty: Int)] = [0: ([], 0)]
        for remaining in (0..<count).reversed() {
            var next: [Int: (parts: [String], penalty: Int)] = [:]
            for start in paths.keys.sorted() {
                guard let path = paths[start], start < n - remaining else { continue }
                for end in (start + 1)...min(start + 6, n - remaining) where n - end <= remaining * 6 {
                    let part = String(decoding: bytes[start..<end], as: UTF8.self)
                    if end == start + 1, let previous = path.parts.last,
                       validSyllables.contains(previous + part) { continue }
                    let penalty = path.penalty + (end == start + 1 ? 1 : 0)
                    if validSyllables.contains(part), penalty < (next[end]?.penalty ?? Int.max) {
                        next[end] = (path.parts + [part], penalty)
                    }
                }
            }
            if next.isEmpty { return nil }
            paths = next
        }
        return paths[n]?.parts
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

}
