import Foundation
import Testing
@testable import TypeFlow

struct TypingExperienceParityTests {
    // MARK: - 1. Rime Personal Schema + Full-to-Initials Linkage & Recall

    @Test func preparePersonalSchemaSwitchesToScriptTranslatorAndDetachesCleanly() {
        let schema = """
        schema:
          dependencies:
            - melt_eng
            - typeflow_user
        engine:
          translators:
            - script_translator
            - table_translator@typeflow_user
        """

        let enabled = RimeEngine.preparePersonalSchema(schema, usePersonal: true)
        #expect(enabled.contains("- typeflow_user"))
        #expect(enabled.contains("- script_translator@typeflow_user"))
        #expect(!enabled.contains("table_translator@typeflow_user"))

        let detached = RimeEngine.preparePersonalSchema(schema, usePersonal: false)
        #expect(!detached.contains("typeflow_user"))
        #expect(detached.contains("- script_translator"))

        let detachedScript = RimeEngine.preparePersonalSchema(enabled, usePersonal: false)
        #expect(!detachedScript.contains("typeflow_user"))
        #expect(detachedScript.contains("- script_translator"))
    }

    @Test func extractInitialsHandlesCompactAndDelimitedPinyin() {
        #expect(LocalCandidateReranker.extractInitials(code: "wangchuqi", text: "王楚淇") == "wcq")
        #expect(LocalCandidateReranker.extractInitials(code: "wang chu qi", text: "王楚淇") == "wcq")
        #expect(LocalCandidateReranker.extractInitials(code: "xi'an", text: "西安") == "xa")
        #expect(LocalCandidateReranker.extractInitials(code: "zhuangtai", text: "状态") == "zt")
        #expect(LocalCandidateReranker.extractInitials(code: "wcq", text: "王楚淇") == nil)
        #expect(LocalCandidateReranker.extractInitials(code: "wangchuqi", text: "王") == nil)
        #expect(LocalCandidateReranker.extractInitials(code: "swift", text: "Swift") == nil)
    }

    @Test func fullPinyinCommitLinksToInitialsRerankAndSuggestedTerms() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)

        ranker.recordLocalCommit(code: "wangchuqi", text: "王楚淇", rank: 2, prevText: "")

        let page = ["我出去", "无从起", "王楚淇"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }
        let ranked = ranker.rerank(candidates: page, code: "wcq", prevText: "")
        #expect(ranked.items.first?.text == "王楚淇")
        #expect(ranked.indexMap.first == 2)

        #expect(ranker.suggestedPersonalTerms(forCode: "wangchuqi", limit: 2) == ["王楚淇"])
        #expect(ranker.suggestedPersonalTerms(forCode: "wcq", limit: 2) == ["王楚淇"])

        // Reloading from cache preserves derived initials boost
        let reloaded = LocalCandidateReranker(cacheURL: cache)
        #expect(reloaded.suggestedPersonalTerms(forCode: "wcq", limit: 2) == ["王楚淇"])

        // Synced bundle also populates initials boost & orders by score descending
        ranker.applySyncedBundle(
            version: 1,
            unigramBoost: [
                "wangchuqi": [["王楚淇", 2.0]],
                "wochongqu": [["我重去", 5.0]]
            ],
            contextBigrams: [
                "今天": [["开会", 3.0], ["摸鱼", 0.5]]
            ]
        )
        #expect(ranker.suggestedPersonalTerms(forCode: "wcq", limit: 2) == ["我重去", "王楚淇"])
        #expect(ranker.topNextTerms(after: "今天", limit: 5) == ["开会"])

        // Blocking removes term from initials suggestions, rerank, and bigrams
        ranker.blockLocalTerm("王楚淇")
        ranker.blockLocalTerm("开会")
        #expect(!ranker.suggestedPersonalTerms(forCode: "wcq", limit: 5).contains("王楚淇"))
        #expect(!ranker.suggestedPersonalTerms(forCode: "wangchuqi", limit: 5).contains("王楚淇"))
        #expect(ranker.rerank(candidates: page, code: "wcq", prevText: "").items.allSatisfy { $0.text != "王楚淇" })
        #expect(!ranker.topNextTerms(after: "今天", limit: 5).contains("开会"))
    }

    // MARK: - 2. Post-Commit Zero-Keystroke Next-Word Prediction

    @Test func nextWordPredictorPrioritizesLearnedThenSessionThenCuratedAndFiltersBlocked() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)

        // 1. Personal bigram ("今天" -> "写代码")
        ranker.recordLocalCommit(code: "xiedaima", text: "写代码", rank: 1, prevText: "今天")

        // 2. Session hint ("今天" -> "吃火锅", streak >= 2)
        var hints = SessionPreferences()
        hints.record(category: "chat", code: "chihuoguo", word: "吃火锅", previous: "今天")
        hints.record(category: "chat", code: "chihuoguo", word: "吃火锅", previous: "今天")

        let preds = NextWordPredictor.predict(
            after: "今天",
            reranker: ranker,
            sessionHints: hints,
            category: "chat",
            limit: 5
        )
        #expect(preds.count == 5)
        #expect(preds[0] == "写代码")
        #expect(preds[1] == "吃火锅")
        // Curated 2-char fallback for "今天" starts with "天气", "晚上", "早上"...
        #expect(preds[2] == "天气")

        // Blocking a curated or learned term excludes it from predictions
        ranker.blockLocalTerm("天气")
        ranker.blockLocalTerm("写代码")
        let filtered = NextWordPredictor.predict(
            after: "今天",
            reranker: ranker,
            sessionHints: hints,
            category: "chat",
            limit: 5
        )
        #expect(!filtered.contains("写代码"))
        #expect(!filtered.contains("天气"))
        #expect(filtered.first == "吃火锅")

        // Non-CJK context yields no predictions
        #expect(NextWordPredictor.predict(after: "Swift", reranker: ranker, limit: 5).isEmpty)
    }

    // MARK: - 3. Offline CJK-Latin Spacing & Auto-Pair Punctuation

    @Test func applyCJKSpacingAndAutoPairPunctuation() {
        #expect(OfflineTools.applyCJKSpacing("使用Swift开发") == "使用 Swift 开发")
        #expect(OfflineTools.applyCJKSpacing("使用 Swift 开发") == "使用 Swift 开发")
        #expect(OfflineTools.applyCJKSpacing("版本2026发布") == "版本 2026 发布")
        #expect(OfflineTools.applyCJKSpacing("开发", precedingCharacter: "t") == " 开发")
        #expect(OfflineTools.applyCJKSpacing("Swift", precedingCharacter: "用") == " Swift")
        #expect(OfflineTools.applyCJKSpacing("开发", precedingCharacter: " ") == "开发")
        #expect(OfflineTools.applyCJKSpacing("你好世界", precedingCharacter: "你") == "你好世界")

        // URLs, emails, and file paths are left untouched
        #expect(OfflineTools.applyCJKSpacing("https://example.com/文档") == "https://example.com/文档")
        #expect(OfflineTools.applyCJKSpacing("test@example.com") == "test@example.com")
        #expect(OfflineTools.applyCJKSpacing("C:\\Users\\文档") == "C:\\Users\\文档")
        #expect(OfflineTools.applyCJKSpacing("/usr/local/文档") == "/usr/local/文档")

        // Auto-pair Chinese punctuation
        #expect(OfflineTools.autoPairPunctuation(for: "(") == "（）")
        #expect(OfflineTools.autoPairPunctuation(for: "[") == "【】")
        #expect(OfflineTools.autoPairPunctuation(for: "\"") == "“”")
        #expect(OfflineTools.autoPairPunctuation(for: "'") == "‘’")
        #expect(OfflineTools.autoPairPunctuation(for: "<") == "《》")
        #expect(OfflineTools.autoPairPunctuation(for: ")") == nil)
        #expect(OfflineTools.autoPairPunctuation(for: "a") == nil)
    }

    // MARK: - 4. TypeFlowConfig Defaults & Codable Round-Trip

    @Test func predictionToggleAppliesToInitialAndChainedWordsOnly() {
        var config = TypeFlowConfig.default
        let initial = config
        #expect(NextWordPredictor.shouldShow(after: "今天", config: config))
        config.enableNextWordPrediction = false
        #expect(!NextWordPredictor.shouldShow(after: "今天", config: config))
        #expect(!NextWordPredictor.shouldShow(after: "天气", config: config))
        #expect(config.sameLearningSettings(as: initial))
        #expect(config.enableEmojiSuggestions == initial.enableEmojiSuggestions)
        config.enableNextWordPrediction = true
        #expect(NextWordPredictor.shouldShow(after: "天气", config: config))
        #expect(!NextWordPredictor.shouldShow(after: "Swift", config: config))
    }

    @Test func configTypingExperienceFlagsDefaultAndRoundTrip() throws {
        let def = TypeFlowConfig.default
        #expect(def.enableNextWordPrediction == true)
        #expect(def.enableAutoPairPunctuation == true)

        let decodedEmpty = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        #expect(decodedEmpty.enableNextWordPrediction == true)
        #expect(decodedEmpty.enableAutoPairPunctuation == true)

        var updated = decodedEmpty
        updated.enableNextWordPrediction = false
        updated.enableAutoPairPunctuation = false
        let roundTripped = try JSONDecoder().decode(TypeFlowConfig.self, from: JSONEncoder().encode(updated))
        #expect(roundTripped.enableNextWordPrediction == false)
        #expect(roundTripped.enableAutoPairPunctuation == false)
        #expect(roundTripped == updated)
    }
}
