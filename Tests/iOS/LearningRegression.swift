import Foundation

@main
struct LearningRegression {
    static func main() {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        var config = TypeFlowConfig.default
        let store = LocalLearningStore(directory: dir, config: config)
        let engine = LocalPinyinEngine(learning: store)
        func terms(_ code: String) -> [String] {
            store.personalTerms(forCompactCode: code).map(\.term)
        }
        func entry(_ text: String, _ weight: Int, _ source: String = "client_sync") -> SyncedLexiconEntry {
            SyncedLexiconEntry(id: text, term: text, pinyin: "wang chu qi", weight: weight,
                               source: source, note: "", device_id: nil, version: 1, updated_at: nil)
        }
        func first(_ words: [String], code: String = "", prev: String = "") -> String? {
            let items = words.map { LocalCandidate(text: $0, consumedCount: 1, baseScore: 0) }
            return store.rerank(candidates: items, code: code, prevText: prev).first?.text
        }
        store.recordLocalCommit(code: "wcq", text: "王楚淇", rank: 2, prevText: "")
        precondition(terms("wangcq").isEmpty)
        store.updatePersonalEntries([entry("王楚淇", 200), entry("王楚琪", 400), entry("王楚奇", 150, "commit_learned")])
        for code in ["wcq", "wchuq", "wangcq", "wangchuq", "wcqi", "wangchuqi"] {
            precondition(terms(code) == ["王楚琪", "王楚淇", "王楚奇"])
        }
        precondition(first(["王楚琪", "王楚淇"], code: "wangchuqi") == "王楚淇")
        store.applySyncedBundle(version: 1, unigramBoost: ["wangchuqi": [["王初期", 1.0]]],
            contextBigrams: ["淇": [["短词", 30]], "王楚淇": [["搭配", 0.999]], "今天找王楚淇": [["长词", 1]]])
        store.recordLocalCommit(code: "wchuq", text: "王初期", rank: 2, prevText: "")
        precondition(store.personalTerms(forCompactCode: "wangchuqi").first { $0.term == "王初期" }?.weight == 150)
        precondition(engine.predictNextWords(after: "我今天找王楚淇", limit: 3) == ["长词", "搭配", "短词"])
        precondition(engine.predictNextWords(after: "今天王楚淇", limit: 1) == ["搭配"])
        precondition(first(["短词", "搭配"], prev: "今天王楚淇") == "搭配")
        precondition(first(["短词", "搭配"], prev: "王楚，淇") == "短词")
        precondition(engine.predictNextWords(after: "王楚淇！").isEmpty)
        precondition(!engine.predictNextWords(after: "王楚，淇").contains("搭配"))
        store.recordLocalCommit(code: "", text: "本地", rank: 1, prevText: "今天王楚淇")
        precondition(store.topNextTerms(after: "和今天王楚淇").first == "本地")
        precondition(engine.query(rawInput: "wangcq").candidates.contains { $0.text == "王初期" && $0.isPersonal })
        config.excludedLearningTerms = "wcq"
        store.configureLearning(config)
        precondition(first(["王楚琪", "王楚淇"], code: "wangchuqi") == "王楚琪")
        config.excludedLearningTerms = "初期，今天"
        store.configureLearning(config)
        precondition(!terms("wcq").contains("王初期"))
        precondition(store.topNextTerms(after: "今天王楚淇").isEmpty)
        precondition(!engine.query(rawInput: "wangcq", prevText: "今天").candidates.contains { $0.text == "王楚奇" && $0.isPersonal })
        config.enableLocalLearning = false
        config.excludedLearningTerms = ""
        store.configureLearning(config)
        precondition(terms("wcq") == ["王楚琪", "王楚淇"])
        precondition(first(["王楚琪", "王楚淇"], code: "wangchuqi") == "王楚琪")
        precondition(store.topNextTerms(after: "王楚淇").isEmpty)
        precondition(!engine.predictNextWords(after: "吃").isEmpty)
        store.blockLocalTerm("饭")
        precondition(!engine.predictNextWords(after: "吃").contains("饭"))
        config.enableLocalLearning = true
        store.configureLearning(config)
        store.selectScope("other")
        precondition(terms("wcq").isEmpty && store.topNextTerms(after: "王楚淇").isEmpty)
        store.selectScope(config.learningScope)
        precondition(terms("wangcq").contains("王初期"))
        precondition(store.topNextTerms(after: "今天王楚淇").first == "本地")
        let now = Int(Date().timeIntervalSince1970)
        store.applySyncedBundle(version: 2, unigramBoost: [:], contextBigrams: [:],
            tombstones: ["wangchuqi\t王楚琪": now, "wangcq\t王楚淇": now])
        precondition(!terms("wcq").contains("王楚琪"))
        precondition(!terms("wangcq").contains("王楚淇"))
        store.blockLocalTerm("王楚淇")
        precondition(!terms("wcq").contains("王楚淇"))
        store.selectScope("context-ranking")
        store.applySyncedBundle(version: 1, unigramBoost: [
            "wangchuqi": [["王楚淇", 30]], "wochuqu": [["我出去", 0.4]],
            "zhujidizhi": [["主机地址", 0.4]]
        ], contextBigrams: ["今天": [["我出去", 0.999], ["前缀", 30], ["词", 30]]])
        func query(_ context: String) -> [LocalCandidate] {
            engine.query(rawInput: "wcq", prevText: context).candidates
        }
        precondition(query("").first?.text == "王楚淇")
        precondition(query("就在今天").first?.text == "我出去")
        precondition(query("今天。").first?.text == "王楚淇")
        precondition(engine.query(rawInput: "zjdz", limit: 5).candidates.contains { $0.isPersonal && $0.text == "主机地址" })
        let interleaved = [
            LocalCandidate(text: "王楚淇", consumedCount: 3, baseScore: 100, isPersonal: true),
            LocalCandidate(text: "普通", consumedCount: 3, baseScore: 110),
            LocalCandidate(text: "词", consumedCount: 3, baseScore: 90, isPersonal: true),
            LocalCandidate(text: "前缀", consumedCount: 2, baseScore: 80, isPersonal: true),
            LocalCandidate(text: "我出去", consumedCount: 3, baseScore: 70, isPersonal: true)
        ]
        precondition(store.rerank(candidates: interleaved, code: "wcq", prevText: "今天").map(\.text)
                     == ["我出去", "普通", "词", "前缀", "王楚淇"])
        config.excludedLearningTerms = "今天"
        store.configureLearning(config)
        precondition(!query("就在今天").contains { $0.isPersonal })
        config.excludedLearningTerms = "出去"
        store.configureLearning(config)
        precondition(query("今天").first?.text == "王楚淇")
        config.excludedLearningTerms = ""
        config.enableLocalLearning = false
        store.configureLearning(config)
        precondition(!query("今天").contains { $0.isPersonal })
        config.enableLocalLearning = true
        store.configureLearning(config)
        precondition(query("今天").first?.text == "我出去")
        store.blockLocalTerm("我出去")
        precondition(!query("今天").contains { $0.text == "我出去" })
        store.applySyncedBundle(version: 2, unigramBoost: [:], contextBigrams: [:])
        precondition(!engine.query(rawInput: "zjdz").candidates.contains { $0.isPersonal && $0.text == "主机地址" })
        print("iOS learning regression passed")
    }
}
