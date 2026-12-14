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

        // MARK: - P0/P1 Adaptive Learning & Typing Experience Regression Suite

        runSpeculativeAntiPollutionTests(dir: dir)
        runMisselectionTrackerTests(dir: dir)
        runExplicitControlAndResetStampTests(dir: dir)
        runDecayAndLongContextTests(dir: dir)
        runConsecutivePhraseTrackerTests(dir: dir)
        runMixedCJKAndShortASCIIGuardTests(dir: dir)
        runTypingMetricsStoreTests(dir: dir)

        print("iOS learning regression passed")
    }

    // 1. Speculative auto-phrase visible in slots 2..5 and NEVER displacing existing Top-1, then promoted once actively committed.
    private static func runSpeculativeAntiPollutionTests(dir: URL) {
        var cfg = TypeFlowConfig.default
        cfg.enableLocalLearning = true
        let store = LocalLearningStore(directory: dir, config: cfg)
        store.selectScope("p0-speculative")
        let t0: TimeInterval = 1_750_000_000

        store.registerSpeculativePhrase(code: "rgznmx", text: "人工智能模型", now: t0)
        precondition(store.isSpeculative(code: "rgznmx", text: "人工智能模型"))

        let baseCandidates = [
            LocalCandidate(text: "人工只能木星", consumedCount: 6, baseScore: 100),
            LocalCandidate(text: "人工职能模型", consumedCount: 6, baseScore: 80),
            LocalCandidate(text: "人公智能模型", consumedCount: 6, baseScore: 70)
        ]
        let rankedBefore = store.rerank(
            candidates: baseCandidates,
            code: "rgznmx",
            prevText: "",
            fullConsumeCount: 6,
            now: t0
        )
        // Speculative phrase must appear in slots 2..5 (indices 1..4) and NEVER grab Top-1
        precondition(rankedBefore.first?.text == "人工只能木星", "Speculative phrase must never displace existing Top-1")
        let specIndex = rankedBefore.firstIndex(where: { $0.text == "人工智能模型" })
        precondition(specIndex != nil && (1...4).contains(specIndex!), "Speculative phrase must be visible in slots 2..5")

        // Once actively committed by the user, it is promoted out of speculative state and can take Top-1
        store.recordLocalCommit(code: "rgznmx", text: "人工智能模型", rank: 2, prevText: "", top1: "人工只能木星", now: t0 + 5)
        precondition(!store.isSpeculative(code: "rgznmx", text: "人工智能模型"))
        let rankedAfter = store.rerank(
            candidates: baseCandidates + [LocalCandidate(text: "人工智能模型", consumedCount: 6, baseScore: 99, isPersonal: true)],
            code: "rgznmx",
            prevText: "",
            fullConsumeCount: 6,
            now: t0 + 10
        )
        precondition(rankedAfter.first?.text == "人工智能模型", "Confirmed phrase should promote to Top-1 after active commit")
    }

    // 2. MisselectionTracker full-word delete + same-code reselection triggers rollback/demotion,
    //    while partial tail delete or reset does NOT false-trigger.
    private static func runMisselectionTrackerTests(dir: URL) {
        let tracker = MisselectionTracker()
        let t0: TimeInterval = 1_750_000_100

        // Partial delete (1 of 2 chars) must NOT trigger
        tracker.recordCommit(code: "shijian", text: "时间", rank: 1, prevText: "今天", now: t0)
        tracker.recordBackspace(deletedCount: 1, now: t0 + 1)
        precondition(tracker.consumeCorrectionIfMatched(code: "shijian", rightText: "事件", now: t0 + 2) == nil)

        // Reset must prevent triggering even after full delete
        tracker.recordCommit(code: "shijian", text: "时间", rank: 1, prevText: "今天", now: t0 + 10)
        tracker.recordBackspace(deletedCount: 2, now: t0 + 11)
        tracker.reset()
        precondition(tracker.consumeCorrectionIfMatched(code: "shijian", rightText: "事件", now: t0 + 12) == nil)

        // Full delete + same-code reselection MUST trigger
        tracker.recordCommit(code: "shijian", text: "时间", rank: 1, prevText: "今天", now: t0 + 20)
        tracker.recordBackspace(deletedCount: 1, now: t0 + 21)
        tracker.recordBackspace(deletedCount: 1, now: t0 + 22)
        let signal = tracker.consumeCorrectionIfMatched(code: "shijian", rightText: "事件", now: t0 + 24)
        precondition(signal == MisselectionSignal(code: "shijian", wrongText: "时间", rightText: "事件", wrongRank: 1, prevText: "今天"))
        // Consumed once
        precondition(tracker.consumeCorrectionIfMatched(code: "shijian", rightText: "事件", now: t0 + 25) == nil)

        // Verify LocalLearningStore rollback/demotion on misselect
        var cfg = TypeFlowConfig.default
        cfg.enableLocalLearning = true
        let store = LocalLearningStore(directory: dir, config: cfg)
        store.selectScope("p0-misselect")
        store.recordLocalCommit(code: "shijian", text: "时间", rank: 2, prevText: "今天", now: t0 + 20)
        store.recordLocalMisselect(code: "shijian", wrongText: "时间", rightText: "事件", wrongRank: 1, prevText: "今天", now: t0 + 24)
        let cands = [
            LocalCandidate(text: "时间", consumedCount: 7, baseScore: 100),
            LocalCandidate(text: "事件", consumedCount: 7, baseScore: 100)
        ]
        let ranked = store.rerank(candidates: cands, code: "shijian", prevText: "今天", now: t0 + 25)
        precondition(ranked.first?.text == "事件", "Misselect rollback/demotion should rank rightText above wrongText")
    }

    // 3. Pin/unpin, demote, resetDefault, blockContext (does NOT block word globally),
    //    and cross-device reset_stamps pruning stale local cache.
    private static func runExplicitControlAndResetStampTests(dir: URL) {
        var cfg = TypeFlowConfig.default
        cfg.enableLocalLearning = true
        let store = LocalLearningStore(directory: dir, config: cfg)
        store.selectScope("p0-controls")
        let t0: TimeInterval = 1_750_000_200

        let cands = [
            LocalCandidate(text: "测试", consumedCount: 4, baseScore: 105),
            LocalCandidate(text: "册数", consumedCount: 4, baseScore: 100),
            LocalCandidate(text: "侧室", consumedCount: 4, baseScore: 95)
        ]

        // Pin -> Top-1
        store.pinLocal(code: "ceshi", text: "侧室", now: t0)
        precondition(store.isPinned(code: "ceshi", text: "侧室"))
        precondition(store.rerank(candidates: cands, code: "ceshi", prevText: "", now: t0 + 1).first?.text == "侧室")

        // Unpin -> returns to default order
        store.unpinLocal(code: "ceshi", now: t0 + 2)
        precondition(!store.isPinned(code: "ceshi", text: "侧室"))
        precondition(store.rerank(candidates: cands, code: "ceshi", prevText: "", now: t0 + 3).first?.text == "测试")

        // Demote -> pushes "测试" below "册数"
        store.demoteLocal(code: "ceshi", text: "测试", now: t0 + 4)
        let afterDemote = store.rerank(candidates: cands, code: "ceshi", prevText: "", now: t0 + 5)
        precondition(afterDemote.first?.text == "册数", "Demoted top candidate should drop below runner-up")

        // ResetDefault -> clears demotion and restores default order
        store.resetLocal(code: "ceshi", text: "测试", now: t0 + 6)
        let afterReset = store.rerank(candidates: cands, code: "ceshi", prevText: "", now: t0 + 7)
        precondition(afterReset.first?.text == "测试", "Reset should restore default ordering")

        // BlockContext -> blocks prev -> word pairing without blocking word globally
        store.recordLocalCommit(code: "kaifa", text: "开发", rank: 1, prevText: "正在", now: t0 + 8)
        precondition(store.topNextTerms(after: "正在", now: t0 + 9).contains("开发"))
        store.blockLocalContext(prevText: "正在", text: "开发", now: t0 + 10)
        precondition(store.isContextBlocked(prevText: "正在", text: "开发"))
        precondition(!store.topNextTerms(after: "正在", now: t0 + 11).contains("开发"))
        precondition(!store.isBlocked(code: "kaifa", text: "开发"), "blockContext must NOT block the word globally")
        let globalCands = [LocalCandidate(text: "开发", consumedCount: 5, baseScore: 100)]
        precondition(store.rerank(candidates: globalCands, code: "kaifa", prevText: "准备", now: t0 + 11).first?.text == "开发")

        // Cross-device reset_stamps prunes stale local boost & local pin
        store.recordLocalCommit(code: "tongbu", text: "同步", rank: 2, prevText: "", now: t0 + 20)
        store.pinLocal(code: "tongbu", text: "同步", now: t0 + 20)
        precondition(store.isPinned(code: "tongbu", text: "同步"))
        store.applySyncedBundle(
            version: 1,
            unigramBoost: [:],
            contextBigrams: [:],
            pinnedUnigrams: [:],
            resetStamps: [
                "tongbu\t同步": Int(t0 + 100),
                "pin\ttongbu": Int(t0 + 100)
            ],
            now: t0 + 105
        )
        precondition(!store.isPinned(code: "tongbu", text: "同步"), "Newer cross-device reset_stamp must prune stale local pin")
        let syncCands = [
            LocalCandidate(text: "统步", consumedCount: 6, baseScore: 100),
            LocalCandidate(text: "同步", consumedCount: 6, baseScore: 100)
        ]
        precondition(store.rerank(candidates: syncCands, code: "tongbu", prevText: "", now: t0 + 106).first?.text == "统步",
                     "Newer cross-device reset_stamp must prune stale local unigram boost")
    }

    // 4. Short-term 24h vs long-term 30d decay & multi-word context (contextNgrams up to 12 chars).
    private static func runDecayAndLongContextTests(dir: URL) {
        var cfg = TypeFlowConfig.default
        cfg.enableLocalLearning = true
        let store = LocalLearningStore(directory: dir, config: cfg)
        store.selectScope("p1-decay-ctx")
        let t0: TimeInterval = 1_750_000_500

        // Commit A once at t0 (gets both short-term 24h and long-term 30d boost)
        store.recordLocalCommit(code: "fangfa", text: "方法", rank: 2, prevText: "", now: t0)
        // Commit B once 5 days later: A's short-term 24h boost has decayed (~1/32) while long-term 30d remains strong,
        // and B's fresh short-term boost gives B the edge right after t0 + 5d.
        let fiveDays: TimeInterval = 5.0 * 86400.0
        store.recordLocalCommit(code: "fangfa", text: "放发", rank: 2, prevText: "", now: t0 + fiveDays)
        let pair = [
            LocalCandidate(text: "方法", consumedCount: 6, baseScore: 100),
            LocalCandidate(text: "放发", consumedCount: 6, baseScore: 100)
        ]
        let rightAfterB = store.rerank(candidates: pair, code: "fangfa", prevText: "", now: t0 + fiveDays + 60)
        precondition(rightAfterB.first?.text == "放发", "Fresh 24h short-term boost should outrank older single commit")

        // After 40 days of inactivity, a 30d-decayed single commit weakens compared to a fresh stronger base candidate
        let fortyDays: TimeInterval = 40.0 * 86400.0
        let pairWithHigherBase = [
            LocalCandidate(text: "防罚", consumedCount: 6, baseScore: 104),
            LocalCandidate(text: "放发", consumedCount: 6, baseScore: 100)
        ]
        let afterLongDecay = store.rerank(candidates: pairWithHigherBase, code: "fangfa", prevText: "", now: t0 + fiveDays + fortyDays)
        precondition(afterLongDecay.first?.text == "防罚", "30d decay should prevent stale commits from dominating forever")

        // Multi-word context up to 12 Han chars (contextNgrams)
        let longCtx = "我们今天下午一起讨论项目" // 12 Han chars
        precondition(longCtx.count == 12)
        store.recordLocalCommit(code: "jindu", text: "进度", rank: 1, prevText: "讨论项目", prevContext: longCtx, now: t0 + 10)
        precondition(store.topNextTerms(after: "前缀" + longCtx, limit: 3, now: t0 + 12).first == "进度")
        let ctxCands = [
            LocalCandidate(text: "近度", consumedCount: 5, baseScore: 100),
            LocalCandidate(text: "进度", consumedCount: 5, baseScore: 100)
        ]
        let ctxRanked = store.rerank(candidates: ctxCands, code: "jindu", prevText: "", prevContext: longCtx, now: t0 + 12)
        precondition(ctxRanked.first?.text == "进度", "12-char multi-word contextNgrams should boost matching candidate")
    }

    // 5. ConsecutivePhraseTracker 3-segment contiguous chain (人工+智能+模型 -> 人工智能模型)
    //    without false formation from non-contiguous pairs.
    private static func runConsecutivePhraseTrackerTests(dir: URL) {
        let url = dir.appendingPathComponent("test-consecutive-phrases.json")
        try? FileManager.default.removeItem(at: url)
        let tracker = ConsecutivePhraseTracker(storageURL: url)
        var t: TimeInterval = 1_750_001_000

        // Non-contiguous commits (reset between segments) must NEVER promote
        for _ in 0..<4 {
            _ = tracker.recordCommit(code: "rengong", text: "人工", now: t); t += 1
            tracker.resetChain()
            _ = tracker.recordCommit(code: "zhineng", text: "智能", now: t); t += 1
            tracker.resetChain()
            let p = tracker.recordCommit(code: "moxing", text: "模型", now: t); t += 1
            precondition(p.isEmpty, "Non-contiguous commits must not form phrase chains")
            tracker.resetChain()
        }

        // 3-segment contiguous chain repeated promotes "人工智能模型" (6 Han chars)
        var promotedAll: [(code: String, phrase: String)] = []
        for _ in 0..<4 {
            tracker.resetChain()
            _ = tracker.recordCommit(code: "rengong", text: "人工", now: t); t += 1
            _ = tracker.recordCommit(code: "zhineng", text: "智能", now: t); t += 1
            let promoted = tracker.recordCommit(code: "moxing", text: "模型", now: t); t += 2
            promotedAll.append(contentsOf: promoted)
        }
        precondition(promotedAll.contains(where: { $0.code == "rengongzhinengmoxing" && $0.phrase == "人工智能模型" }),
                     "3-segment contiguous chain should promote 人工智能模型")
    }

    // 6. Mixed CJK-English (woquKTVla -> 我去KTV啦, AIshurufa -> AI输入法, GitHub, TypeFlow, pinned tbgh -> 同步 GitHub)
    //    + short ASCII anti-hijack (tf, ai, go).
    private static func runMixedCJKAndShortASCIIGuardTests(dir: URL) {
        var cfg = TypeFlowConfig.default
        cfg.enableLocalLearning = true
        let store = LocalLearningStore(directory: dir, config: cfg)
        store.selectScope("p1-mixed-english")
        let engine = LocalPinyinEngine(learning: store)
        let t0: TimeInterval = 1_750_002_000

        // Deliberate mixed CJK-English composition
        let ktvRes = engine.query(rawInput: "woquKTVla")
        precondition(ktvRes.candidates.contains(where: { $0.text == "我去KTV啦" }),
                     "woquKTVla should produce 我去KTV啦, got: \(ktvRes.candidates.prefix(5).map(\.text))")

        let aiRes = engine.query(rawInput: "AIshurufa")
        precondition(aiRes.candidates.contains(where: { $0.text == "AI输入法" }),
                     "AIshurufa should produce AI输入法, got: \(aiRes.candidates.prefix(5).map(\.text))")

        // Brand terms with deliberate mixed case
        precondition(engine.query(rawInput: "GitHub").candidates.first?.text == "GitHub")
        precondition(engine.query(rawInput: "TypeFlow").candidates.first?.text == "TypeFlow")

        // Pinned mixed abbreviation: tbgh -> 同步 GitHub
        store.pinLocal(code: "tbgh", text: "同步 GitHub", now: t0)
        precondition(engine.query(rawInput: "tbgh").candidates.first?.text == "同步 GitHub")

        // Short ASCII anti-hijack (<= 3 chars): tf, ai, go must NOT be auto-boosted above Chinese Top-1 unless pinned
        precondition(MixedInputHelper.isShortASCIIGuarded(code: "tf", text: "tf"))
        precondition(MixedInputHelper.isShortASCIIGuarded(code: "ai", text: "AI"))
        precondition(MixedInputHelper.isShortASCIIGuarded(code: "go", text: "go"))

        for (code, ascii, han) in [("tf", "tf", "头发"), ("ai", "AI", "爱"), ("go", "go", "够")] {
            store.recordLocalCommit(code: code, text: ascii, rank: 2, prevText: "", now: t0)
            let cands = [
                LocalCandidate(text: han, consumedCount: code.count, baseScore: 100),
                LocalCandidate(text: ascii, consumedCount: code.count, baseScore: 100)
            ]
            let ranked = store.rerank(candidates: cands, code: code, prevText: "", now: t0 + 1)
            precondition(ranked.first?.text == han, "Short ASCII \(code)->\(ascii) must not hijack Chinese Top-1 without pin")
        }
    }

    // 7. TypingMetricsStore aggregation, P50/P95 latency, privacy (no raw text/pinyin/app names), and reset().
    private static func runTypingMetricsStoreTests(dir: URL) {
        let metricsURL = dir.appendingPathComponent("test-typing-metrics.json")
        try? FileManager.default.removeItem(at: metricsURL)
        let metrics = TypingMetricsStore(storageURL: metricsURL)
        metrics.reset()

        let secretText = "机密测试词语"
        let secretCode = "jimiceshiciyu"
        let secretApp = "SecretChatApp"

        // Record commits across full, initials, and mixed modes
        metrics.recordCommit(code: secretCode, text: secretText, rank: 1, wasRecalled: false, wasLearned: true, savedKeystrokes: 0)
        metrics.recordCommit(code: "rgzn", text: "人工智能", rank: 2, wasRecalled: true, wasLearned: true, savedKeystrokes: 8)
        metrics.recordCommit(code: "TypeFlow", text: "TypeFlow", rank: 1, wasRecalled: false, wasLearned: false, savedKeystrokes: 0)
        metrics.recordCommit(code: "nihao", text: "你好", rank: 6, wasRecalled: false, wasLearned: false, savedKeystrokes: 0)

        // Record candidate generation latency samples (1.0 ... 20.0 ms) + stability checks
        for i in 1...20 {
            metrics.recordCandidateGeneration(
                code: "rgzn",
                prevText: secretApp,
                top1: i <= 18 ? "人工智能" : "人工职能",
                latencyMs: Double(i),
                hadInitialsRecall: i % 2 == 0
            )
        }
        metrics.recordQuickDeleteRetype(wasLearned: true)
        metrics.recordLearnedCorrectionOrBlock()

        let snap = metrics.snapshot()
        precondition(snap.totalCommits == 4)
        precondition(abs(snap.top1HitRate - 0.5) < 0.001)
        precondition(abs(snap.page1HitRate - 0.75) < 0.001)
        precondition(abs(snap.manualReselectionRate - 0.5) < 0.001)
        precondition(snap.quickDeleteRetypes == 1)
        precondition(abs(snap.quickDeletePerThousand - 250.0) < 0.001)
        precondition(snap.savedKeystrokes == 8)
        precondition(snap.latencyP50Ms == 10.0)
        precondition(snap.latencyP95Ms == 19.0)
        precondition(snap.byMode[.full]?.commits == 2)
        precondition(snap.byMode[.initials]?.commits == 1)
        precondition(snap.byMode[.mixed]?.commits == 1)

        // Privacy check: serialized JSON on disk must contain NO raw text, pinyin, or app names
        let rawJSON = (try? String(contentsOf: metricsURL, encoding: .utf8)) ?? ""
        precondition(!rawJSON.isEmpty)
        precondition(!rawJSON.contains(secretText), "Metrics JSON must never contain raw text")
        precondition(!rawJSON.contains(secretCode), "Metrics JSON must never contain raw pinyin")
        precondition(!rawJSON.contains(secretApp), "Metrics JSON must never contain app names")
        precondition(!rawJSON.contains("人工智能"), "Metrics JSON must never contain committed words")

        // Reset clears all counters and latency ring
        metrics.reset()
        let cleared = metrics.snapshot()
        precondition(cleared.totalCommits == 0)
        precondition(cleared.savedKeystrokes == 0)
        precondition(cleared.latencyP50Ms == 0)
        precondition(cleared.latencyP95Ms == 0)
    }
}
