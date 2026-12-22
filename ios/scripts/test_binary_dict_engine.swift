import Foundation

private var passedTests = 0
private var failedTests = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition() {
        passedTests += 1
    } else {
        failedTests += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

private func nowMs() -> Double {
    ProcessInfo.processInfo.systemUptime * 1000.0
}

@main
struct BinaryDictEngineTests {
    static func main() {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let resDir = cwd.appendingPathComponent("ios/Shared/Resources")

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let config = TypeFlowConfig(hostURL: "", accessToken: "", selectedProfileID: "", cachedProfiles: [])
        let learning = LocalLearningStore(directory: temp, config: config)
        let engine = LocalPinyinEngine(learning: learning)

        // MARK: - 1. Cold-Start Load Latency & Metadata
        let tLoad0 = nowMs()
        engine.loadFromResourceDirectory(resDir)
        let loadMs = nowMs() - tLoad0

        expect(engine.isUsingBinaryStore, "Engine must load zero-copy BinaryDictStore")
        let meta = engine.binaryMetadata
        expect(meta != nil, "BinaryDictStore metadata must be available")
        if let m = meta {
            print(String(format: "[Load] %.2f ms | exactKeys=%d, exactTerms=%d, abbrKeys=%d, abbrEntries=%d, t9Keys=%d, enKeys=%d, bigrams=%d | dict=%.2f MiB, bigram=%.2f MiB",
                         loadMs, m.exactKeyCount, m.exactEntryCount, m.abbrKeyCount, m.abbrEntryCount,
                         m.t9KeyCount, m.enKeyCount, m.bigramCount,
                         Double(m.dictByteSize) / 1048576.0, Double(m.bigramByteSize) / 1048576.0))
            expect(loadMs < 150.0, "Cold start including Swift runtime warmup should be fast (<150ms), got \(loadMs)ms")
            expect(m.exactEntryCount >= 600_000 && m.exactEntryCount <= 750_000,
                   "Chinese exact entries must be in 600k..750k, got \(m.exactEntryCount)")
            expect(m.enKeyCount >= 20_000, "English keys must cover full melt_eng (>=20,000), got \(m.enKeyCount)")
            expect(m.bigramCount >= 500_000, "Wanxiang bigram count must be >=500,000, got \(m.bigramCount)")
            expect(m.dictByteSize >= 16_000_000 && m.dictByteSize <= 25_200_000,
                   "typeflow_dict.bin size should stay within target budget, got \(m.dictByteSize) bytes")
        }

        expect(engine.englishCompletions(for: "git").contains("GitHub"), "English prefix preserves canonical casing")
        expect(engine.englishCompletions(for: "HeLLo").contains("Hello"), "English exact word at sentence start")
        expect(engine.englishCompletions(for: "HELLO").contains("HELLO"), "English caps lock")
        expect(engine.englishCompletions(for: "he2").isEmpty, "Reject non-letter prefix")
        expect(LocalPinyinEngine.englishPrefix(before: "你好 He") == "He", "Replace only the trailing English word")
        expect(LocalPinyinEngine.englishPrefix(before: "Hello ").isEmpty, "Space ends the current word")
        for context in ["", "Hi!  ", "Hi. ", "你好。", "Hi\n", "What?” "] {
            expect(LocalPinyinEngine.isSentenceStart(context), "Sentence start after \(context)")
        }
        expect(!LocalPinyinEngine.isSentenceStart(nil, hasText: true), "Hidden context must not repeatedly capitalize")
        expect(LocalPinyinEngine.isSentenceStart(nil, hasText: false), "Empty field starts a sentence")
        for context in ["Hi ", "3.14", "a, ", "www.", "3."] {
            expect(!LocalPinyinEngine.isSentenceStart(context), "Continue sentence after \(context)")
        }
        let legacy = try? JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        expect(legacy?.englishAutoSpace == true && legacy?.englishAutoCapitalize == true, "Upgrade English defaults")

        // Measure pure warm reload latency (excluding first-time OS dyld / Swift metadata setup)
        let tReload0 = nowMs()
        engine.loadFromResourceDirectory(resDir)
        let reloadMs = nowMs() - tReload0
        print(String(format: "[Reload] %.2f ms", reloadMs))
        expect(reloadMs < 30.0, "BinaryDictStore reload must be < 30 ms, got \(reloadMs) ms")

        // Disable emoji suggestions during pure ranking assertions so index 0/1 checks are deterministic
        ConfigStore.shared.config.enableEmojiSuggestions = false

        for raw in ["P", "Plasma", "iOS", "TypeFlow", "plasmA", "niA", "AIshurufa", "woquKTVla"] {
            for scheme in PinyinScheme.allCases {
                let result = engine.query(rawInput: raw, scheme: scheme)
                expect(result.segmentedDisplay == raw, "Preserve Shift spelling for \(raw)")
                expect(result.candidates.first?.text == raw && result.candidates.first?.consumedCount == raw.count,
                       "Commit complete Shift spelling for \(raw) in \(scheme)")
                let display = engine.quickIncrementalDisplay(previousDisplay: raw + "s", previousRaw: raw + "s",
                                                             newRaw: raw, scheme: scheme)
                expect(display == raw, "Backspace preserves \(raw)")
            }
        }
        let plasma = engine.query(rawInput: "plasma").candidates.first
        expect(plasma?.text == "plasma" && plasma?.consumedCount == 6, "Lowercase English exact match commits once")
        let document = UUID()
        for (before, inserted, tail) in [("中", "plasma", "plasma"), ("foo", "bar", "foobar"), ("", "Plasma", "lasma")] {
            let boundary = ConfirmedLetterBoundary(document: document, before: before, inserted: inserted)
            expect(boundary?.pendingLetters(document: document, tail: tail) == "", "Ignore echoed \(inserted)")
            expect(boundary?.pendingLetters(document: document, tail: tail + "ni") == "ni", "Protect confirmed prefix")
            expect(boundary?.pendingLetters(document: UUID(), tail: tail) == nil, "Do not suppress another document")
            expect(boundary?.pendingLetters(document: document, tail: "hao") == nil, "Release changed context")
        }

        // MARK: - 2. Large Dictionary Coverage (Chinese + Full English)
        do {
            let nihao = engine.query(rawInput: "nihao").candidates.map(\.text)
            expect(nihao.first == "你好", "Expected 'nihao' #1 == 你好, got \(nihao.prefix(5))")

            let zg = engine.query(rawInput: "zhongguo").candidates.map(\.text)
            expect(zg.first == "中国", "Expected 'zhongguo' #1 == 中国, got \(zg.prefix(5))")

            let fangan = engine.query(rawInput: "fangan").candidates.map(\.text)
            expect(fangan.first == "方案", "Expected 'fangan' #1 == 方案, got \(fangan.prefix(5))")

            // Verify multi-char words from large rime-ice dictionaries (base / ext / tencent)
            let rgzn = engine.query(rawInput: "rengongzhineng").candidates.map(\.text)
            expect(rgzn.contains("人工智能"), "Expected '人工智能' in rengongzhineng, got \(rgzn.prefix(5))")

            let sjwl = engine.query(rawInput: "shenjingwangluo").candidates.map(\.text)
            expect(sjwl.contains("神经网络"), "Expected '神经网络' in shenjingwangluo, got \(sjwl.prefix(5))")

            let zljs = engine.query(rawInput: "liangzijisuan").candidates.map(\.text)
            expect(zljs.contains("量子计算"), "Expected '量子计算' in liangzijisuan, got \(zljs.prefix(5))")

            // Full melt_eng English coverage
            for (input, expected) in [
                ("kubernetes", "Kubernetes"),
                ("postgresql", "PostgreSQL"),
                ("architecture", "architecture"),
                ("acknowledgement", "acknowledgement"),
                ("iphone", "iPhone"),
                ("swift", "Swift"),
                ("typescript", "TypeScript"),
                ("benchmark", "benchmark"),
                ("synchronization", "synchronization")
            ] {
                let cands = engine.query(rawInput: input).candidates.map(\.text)
                expect(cands.contains(expected), "Expected English '\(expected)' for '\(input)', got \(cands.prefix(5))")
            }

            // English prefix completion
            let kubePre = engine.query(rawInput: "kubern").candidates.map(\.text)
            expect(kubePre.contains("Kubernetes"), "Expected English prefix 'kubern' -> Kubernetes, got \(kubePre.prefix(5))")

            let archPre = engine.query(rawInput: "archit").candidates.map(\.text)
            expect(archPre.contains("architecture"), "Expected English prefix 'archit' -> architecture, got \(archPre.prefix(5))")
        }

        // MARK: - 3. Wanxiang Bigram Direct Lookup Verification
        do {
            for phrase in ["今天天气", "没有问题", "明天晚上", "去吃饭", "有道理", "这个方案", "方案没有", "不好意思", "什么时候", "不知道", "非常满意", "一起去"] {
                let score = engine.lookupBigramScore(phrase)
                expect(score != nil && score! > 0, "Expected Wanxiang collocation hit for '\(phrase)', got \(String(describing: score))")
            }
            for bad in ["今天天启", "天启真好", "没有文体", "很有倒立", "明天晚商"] {
                let score = engine.lookupBigramScore(bad)
                expect(score == nil, "Expected Wanxiang miss for nonsense '\(bad)', got \(String(describing: score))")
            }
        }

        // MARK: - 4. Offline Long-Sentence Beam DP Disambiguation (With vs Without Bigram)
        do {
            let sentenceCases: [(input: String, accepted: [String])] = [
                ("jintiantianqizhenhao", ["今天天气真好"]),
                ("womingtianwanshangbuquchifanle", ["我明天晚上不去吃饭了"]),
                ("tashuodehenyoudaoli", ["他说的很有道理", "他说得很有道理"]),
                ("zhegefanganmeiyouwenti", ["这个方案没有问题"]),
                ("woyaoqubeijinglvyou", ["我要去北京旅游"]),
                ("nishenmeshihouhuijia", ["你什么时候回家"]),
                ("womenyiqiqukandianyingba", ["我们一起去看电影吧"]),
                ("qingbangwojianchayixiazhegewenti", ["请帮我检查一下这个问题"]),
                ("zhejianshiqingbushihenrongyi", ["这件事情不是很容易"]),
                ("mingtianzaoshangbadiankaihui", ["明天早上八点开会"]),
                ("wobuzhidaozenmebanle", ["我不知道怎么办了"]),
                ("xiexienibangwozhemeduo", ["谢谢你帮我这么多"]),
                ("woyaokanyixiahuiyijiyao", ["我要看一下会议纪要"]),
                ("qingbazhefenwenjianfageiwo", ["请把这份文件发给我"]),
                ("woduizhegejieguofeichangmanyi", ["我对这个结果非常满意"]),
                ("womenxuyaogengduoshijian", ["我们需要更多时间"]),
                ("dajiadoufabiaolezijideyijian", ["大家都发表了自己的意见"]),
                ("tayijingjuedingmingtianchufa", ["他已经决定明天出发"])
            ]

            var hitsWithBigram = 0
            var hitsWithoutBigram = 0

            print("\n=== Offline Long-Sentence Disambiguation (A/B) ===")
            for tc in sentenceCases {
                engine.setBigramEnabled(false)
                let noBiTop = engine.query(rawInput: tc.input, allowFuzzy: false).candidates.first?.text ?? ""
                let okNoBi = tc.accepted.contains(noBiTop)
                if okNoBi { hitsWithoutBigram += 1 }

                engine.setBigramEnabled(true)
                let t0 = nowMs()
                let res = engine.query(rawInput: tc.input, allowFuzzy: false)
                let dt = nowMs() - t0
                let top = res.candidates.first?.text ?? ""
                let okBi = tc.accepted.contains(top)
                if okBi { hitsWithBigram += 1 }

                let paddedInput = tc.input.padding(toLength: 34, withPad: " ", startingAt: 0)
                print(String(format: "  %@ | noBigram=%@ | withBigram=%@ (%.2f ms) [%@]",
                             paddedInput, noBiTop, top, dt, okBi ? "PASS" : "MISS"))
                expect(okBi, "Long sentence '\(tc.input)' expected one of \(tc.accepted), got '\(top)' (top3: \(res.candidates.prefix(3).map(\.text)))")
                expect(dt < 15.0, "Long sentence '\(tc.input)' query should be < 15 ms, got \(dt) ms")
            }
            print("Long-sentence Top-1 accuracy: without Bigram = \(hitsWithoutBigram)/\(sentenceCases.count), with Wanxiang Bigram = \(hitsWithBigram)/\(sentenceCases.count)\n")
            expect(hitsWithBigram >= hitsWithoutBigram, "Wanxiang Bigram must maintain or improve long-sentence accuracy")
            engine.setBigramEnabled(true)
        }

        // MARK: - 5. Input Modes: Fuzzy, Shuangpin, Abbr/Mixed, T9, Shortcodes, Tools, Context, Next-Letter
        do {
            // 5a. Fuzzy pinyin
            let tinjian = engine.query(rawInput: "tinjian", fuzzyOptions: .default).candidates.map(\.text)
            expect(tinjian.contains("听见"), "Fuzzy 'tinjian' should match 听见, got \(tinjian.prefix(5))")

            let zidao = engine.query(rawInput: "zidao", fuzzyOptions: .default).candidates.map(\.text)
            expect(zidao.contains("知道"), "Fuzzy 'zidao' should match 知道, got \(zidao.prefix(5))")

            // 5b. Shuangpin (Flypy & Ziranma)
            let flypyNihao = engine.query(rawInput: "nihc", scheme: .flypy).candidates.map(\.text)
            expect(flypyNihao.first == "你好", "Flypy 'nihc' should rank 你好 #1, got \(flypyNihao.prefix(5))")

            let flypyTinjian = engine.query(rawInput: "tkjm", scheme: .flypy).candidates.map(\.text)
            expect(flypyTinjian.contains("听见"), "Flypy 'tkjm' should match 听见, got \(flypyTinjian.prefix(5))")

            let zrmNihao = engine.query(rawInput: "nihk", scheme: .ziranma).candidates.map(\.text)
            expect(zrmNihao.first == "你好", "Ziranma 'nihk' should rank 你好 #1, got \(zrmNihao.prefix(5))")

            // 5c. Pure initials & Mixed full+initial
            let wzmzd = engine.query(rawInput: "wzmzd").candidates.map(\.text)
            expect(wzmzd.first == "我怎么知道", "Initials 'wzmzd' should rank 我怎么知道 #1, got \(wzmzd.prefix(5))")

            let wozmzd = engine.query(rawInput: "wozmzd").candidates.map(\.text)
            expect(wozmzd.contains("我怎么知道"), "Mixed 'wozmzd' should match 我怎么知道, got \(wozmzd.prefix(5))")

            let nsmsh = engine.query(rawInput: "nsmsh").candidates.map(\.text)
            expect(nsmsh.first == "你什么时候", "Initials 'nsmsh' should rank 你什么时候 #1, got \(nsmsh.prefix(5))")

            let nih = engine.query(rawInput: "nih").candidates.map(\.text)
            expect(nih.contains("你好"), "Mixed 'nih' should match 你好, got \(nih.prefix(5))")

            let jint = engine.query(rawInput: "jint").candidates.map(\.text)
            expect(jint.contains("今天"), "Mixed 'jint' should match 今天, got \(jint.prefix(5))")

            // 5d. T9 9-key
            let t9Nihao = engine.queryT9(digits: "64426")
            expect(t9Nihao.candidates.map(\.text).contains("你好"), "T9 '64426' should match 你好, got \(t9Nihao.candidates.prefix(5).map(\.text))")
            expect(t9Nihao.t9Syllables.contains("ni"), "T9 '64426' leading syllables should include 'ni', got \(t9Nihao.t9Syllables)")

            let t9Pinned = engine.queryT9(digits: "64426", selectedSyllable: "ni")
            expect(t9Pinned.candidates.first?.text == "你好", "T9 '64426' pinned 'ni' should rank 你好 #1, got \(t9Pinned.candidates.prefix(5).map(\.text))")

            // 5e. Single-letter shortcodes & offline calendar/calculator
            expect(engine.query(rawInput: "d").candidates.first?.text == "的", "Shortcode 'd' -> 的")
            expect(engine.query(rawInput: "w").candidates.first?.text == "我", "Shortcode 'w' -> 我")
            expect(engine.query(rawInput: "rq").candidates.first?.text.contains("-") == true, "Offline calendar 'rq' should produce date")
            expect(LocalPinyinEngine.evaluateOfflineCalculation("-2+3*4") == "10", "Offline calculator '-2+3*4' == 10")

            // 5f. Contextual next-word prediction
            let nextAfterToday = engine.predictNextWords(after: "今天", limit: 10)
            expect(nextAfterToday.contains("天气"), "Next words after '今天' should include '天气', got \(nextAfterToday)")

            // 5g. Single-query latency benchmark (< 2 ms average over 50 realistic queries)
            let benchInputs = [
                "nihao", "zhongguo", "wzmzd", "wozmzd", "jintian", "tianqi", "fangan",
                "kubernetes", "postgresql", "swift", "kubern", "tinjian", "rengongzhineng",
                "jintiantianqizhenhao", "zhegefanganmeiyouwenti", "nih", "jint"
            ]
            let bStart = nowMs()
            for _ in 0..<3 {
                for q in benchInputs {
                    _ = engine.query(rawInput: q)
                }
            }
            let totalBenchMs = nowMs() - bStart
            let avgMs = totalBenchMs / Double(benchInputs.count * 3)
            print(String(format: "[Benchmark] %d queries in %.2f ms (avg %.3f ms/query)",
                         benchInputs.count * 3, totalBenchMs, avgMs))
            expect(avgMs < 2.0, "Average single-query latency must be < 2.0 ms, got \(avgMs) ms")
        }

        // MARK: - 6. Dictionary-only queries bypass personal data for every decoder
        do {
            let sentence = "jintiantianqizhenhao"
            let baseline = engine.query(rawInput: sentence).candidates
            learning.updatePersonalEntries([
                SyncedLexiconEntry(id: "1", term: "私词", pinyin: "ni hao", weight: 500, source: "manual",
                                   note: "", device_id: nil, version: 1, updated_at: nil),
                SyncedLexiconEntry(id: "2", term: "私密", pinyin: "jin tian", weight: 500, source: "client_sync",
                                   note: "", device_id: nil, version: 1, updated_at: nil)
            ])
            learning.pinLocal(code: "nihao", text: "置顶")
            learning.blockLocalTerm("你好")

            func queries(dictionaryOnly: Bool) -> [[LocalCandidate]] {
                [
                    engine.query(rawInput: "nihao", prevText: "前文", dictionaryOnly: dictionaryOnly),
                    engine.query(rawInput: "nihc", prevText: "前文", scheme: .flypy, dictionaryOnly: dictionaryOnly),
                    engine.queryT9(digits: "64426", selectedSyllable: "ni", prevText: "前文", dictionaryOnly: dictionaryOnly)
                ].map(\.candidates)
            }

            let normal = queries(dictionaryOnly: false)
            for candidates in normal {
                expect(candidates.contains { $0.text == "私词" }, "Normal query includes manual terms")
                expect(!candidates.contains { $0.text == "你好" }, "Normal query applies blocks")
            }
            expect(normal[0].first?.text == "置顶", "Normal query applies pins")
            for candidates in queries(dictionaryOnly: true) {
                expect(candidates.first?.text == "你好", "Dictionary-only query restores 你好")
                expect(!candidates.contains { $0.isPersonal || $0.text == "私词" || $0.text == "置顶" },
                       "Dictionary-only query excludes manual terms and pins")
            }
            expect(engine.query(rawInput: sentence).candidates != baseline, "Synced prefix changes normal candidates")
            expect(engine.query(rawInput: sentence, prevText: "前文", dictionaryOnly: true).candidates == baseline,
                   "Dictionary-only sentence and prefix candidates match a clean store")
            expect(queries(dictionaryOnly: false) == normal, "Isolation does not alter subsequent normal queries")
        }

        print("BinaryDictEngine tests finished: \(passedTests) passed, \(failedTests) failed")
        if failedTests > 0 {
            exit(1)
        }
    }
}
