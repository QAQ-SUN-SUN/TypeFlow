import XCTest
@testable import TypeFlow

final class LearningV010Tests: XCTestCase {
    private func makeTempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("typeflow-v010-\(name)-\(UUID().uuidString).json")
    }

    // MARK: - 1. Speculative Auto-Phrase Anti-Pollution & Promotion

    func testSpeculativePhraseNeverDisplacesTop1UntilActivelyCommitted() {
        let cache = makeTempURL("speculative")
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)

        ranker.registerSpeculativePhrase(code: "rengongzhineng", text: "人工智能")
        XCTAssertTrue(ranker.isSpeculative(code: "rengongzhineng", text: "人工智能"))

        let native = [
            RimeCandidateItem(id: 0, text: "人工只能", comment: ""),
            RimeCandidateItem(id: 1, text: "人工职农", comment: "")
        ]
        let before = ranker.rerank(
            candidates: native,
            code: "rengongzhineng",
            prevText: "",
            recallLimit: 3
        )
        XCTAssertEqual(before.items.first?.text, "人工只能", "Speculative phrase must never displace existing Top-1")
        let specIndex = before.items.firstIndex(where: { $0.text == "人工智能" })
        XCTAssertNotNil(specIndex, "Speculative phrase should be visible in page 1")
        if let idx = specIndex {
            XCTAssertTrue((1...4).contains(idx), "Speculative phrase should appear in slots 2..5 (0-based 1..4)")
        }

        // Synced speculative phrase with placeholder score 0.4 also must not displace Top-1
        ranker.applySyncedBundle(
            version: 1,
            unigramBoost: ["rengongzhineng": [["人工智能", 0.4]]],
            contextBigrams: [:],
            speculativeUnigrams: ["rengongzhineng": ["人工智能"]]
        )
        let syncedBefore = ranker.rerank(
            candidates: native,
            code: "rengongzhineng",
            prevText: "",
            recallLimit: 3
        )
        XCTAssertEqual(syncedBefore.items.first?.text, "人工只能")
        XCTAssertTrue(syncedBefore.items.dropFirst().contains(where: { $0.text == "人工智能" }))

        // Actively committing promotes the phrase out of speculative status so it can take Top-1
        ranker.recordLocalCommit(code: "rengongzhineng", text: "人工智能", rank: 2, prevText: "")
        XCTAssertFalse(ranker.isSpeculative(code: "rengongzhineng", text: "人工智能"))

        let after = ranker.rerank(
            candidates: native,
            code: "rengongzhineng",
            prevText: "",
            recallLimit: 3
        )
        XCTAssertEqual(after.items.first?.text, "人工智能", "Actively committed phrase should be promoted to Top-1")
    }

    // MARK: - 2. MisselectionTracker & Rollback/Demotion

    func testMisselectionTrackerFullDeleteTriggersRollbackWhilePartialOrResetDoesNot() {
        let tracker = MisselectionTracker()
        let t0: TimeInterval = 1_700_000_000

        // Partial tail delete (1 of 2 chars) must NOT false-trigger
        tracker.recordCommit(code: "ceshi", text: "测试", rank: 1, prevText: "准备", now: t0)
        tracker.recordBackspace(now: t0 + 0.5)
        XCTAssertNil(tracker.consumeCorrectionIfMatched(code: "ceshi", rightText: "侧室", now: t0 + 1.0))

        // Reset after full delete must NOT false-trigger
        tracker.recordCommit(code: "ceshi", text: "测试", rank: 1, prevText: "准备", now: t0 + 10)
        tracker.recordBackspace(now: t0 + 10.3)
        tracker.recordBackspace(now: t0 + 10.6)
        tracker.reset()
        XCTAssertNil(tracker.consumeCorrectionIfMatched(code: "ceshi", rightText: "侧室", now: t0 + 11.0))

        // Full-word delete + same-code different-candidate reselection triggers correction signal
        tracker.recordCommit(code: "ceshi", text: "测试", rank: 1, prevText: "准备", now: t0 + 20)
        tracker.recordBackspace(now: t0 + 20.4)
        tracker.recordBackspace(now: t0 + 20.8)
        let signal = tracker.consumeCorrectionIfMatched(code: "ceshi", rightText: "侧室", now: t0 + 21.5)
        XCTAssertEqual(
            signal,
            MisselectionSignal(code: "ceshi", wrongText: "测试", rightText: "侧室", wrongRank: 1, prevText: "准备")
        )
        // Signal is consumed once
        XCTAssertNil(tracker.consumeCorrectionIfMatched(code: "ceshi", rightText: "侧室", now: t0 + 22.0))

        // Applying the misselection signal rolls back/demotes wrongText and boosts rightText
        let cache = makeTempURL("misselect")
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let candidates = [
            RimeCandidateItem(id: 0, text: "测试", comment: ""),
            RimeCandidateItem(id: 1, text: "侧室", comment: "")
        ]
        ranker.recordLocalCommit(code: "ceshi", text: "测试", rank: 1, prevText: "准备", now: t0 + 20)
        if let signal {
            ranker.recordLocalMisselect(
                code: signal.code,
                wrongText: signal.wrongText,
                rightText: signal.rightText,
                wrongRank: signal.wrongRank,
                prevText: signal.prevText,
                now: t0 + 21.5
            )
        }
        let reranked = ranker.rerank(candidates: candidates, code: "ceshi", prevText: "准备", now: t0 + 22.0)
        XCTAssertEqual(reranked.items.map(\.text), ["侧室", "测试"])
    }

    // MARK: - 3. Explicit Controls & Cross-Device Reset Stamps

    func testExplicitControlsAndResetStampsPruneStaleLocalCache() {
        let cache = makeTempURL("controls")
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let t0: TimeInterval = 1_700_000_000
        let candidates = [
            RimeCandidateItem(id: 0, text: "测试", comment: ""),
            RimeCandidateItem(id: 1, text: "侧室", comment: ""),
            RimeCandidateItem(id: 2, text: "策士", comment: "")
        ]

        // Pin & unpin
        ranker.pinLocal(code: "ceshi", text: "策士", now: t0)
        XCTAssertTrue(ranker.isPinned(code: "ceshi", text: "策士"))
        XCTAssertEqual(ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0).items.first?.text, "策士")

        ranker.unpinLocal(code: "ceshi", now: t0 + 1)
        XCTAssertFalse(ranker.isPinned(code: "ceshi", text: "策士"))
        XCTAssertEqual(ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 2).items.first?.text, "测试")

        // Demote & resetDefault
        ranker.demoteLocal(code: "ceshi", text: "测试", now: t0 + 3)
        XCTAssertEqual(ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 4).items.first?.text, "侧室")

        ranker.resetLocal(code: "ceshi", text: "测试", now: t0 + 5)
        XCTAssertEqual(ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 6).items.first?.text, "测试")

        // blockContext blocks only the pairing, NOT the word globally
        ranker.recordLocalCommit(code: "ceshi", text: "测试", rank: 1, prevText: "准备", now: t0 + 7)
        XCTAssertTrue(ranker.topNextTerms(after: "准备", now: t0 + 8).contains("测试"))
        ranker.blockLocalContext(prevText: "准备", text: "测试", now: t0 + 9)
        XCTAssertTrue(ranker.isContextBlocked(prevText: "准备", text: "测试"))
        XCTAssertFalse(ranker.topNextTerms(after: "准备", now: t0 + 10).contains("测试"))
        XCTAssertFalse(NextWordPredictor.predict(after: "准备", reranker: ranker).contains("测试"))
        XCTAssertFalse(ranker.isBlocked(text: "测试"), "blockContext must NOT block the word globally")
        XCTAssertTrue(
            ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 10)
                .items.contains(where: { $0.text == "测试" })
        )

        // Cross-device reset_stamps prune stale local cache
        ranker.recordLocalCommit(code: "ceshi", text: "侧室", rank: 2, prevText: "", now: t0 + 20)
        XCTAssertEqual(ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 21).items.first?.text, "侧室")

        ranker.applySyncedBundle(
            version: 2,
            unigramBoost: [:],
            contextBigrams: [:],
            resetStamps: ["ceshi\t侧室": Int(t0 + 25)],
            now: t0 + 30
        )
        XCTAssertEqual(
            ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 31).items.first?.text,
            "测试",
            "Newer remote reset_stamp must prune stale local boost"
        )
    }

    // MARK: - 4. Short/Long Decay, Multi-Word Context N-grams, and App-Category Scene Preferences

    func testShortVsLongDecayMultiWordContextAndScenePreferences() {
        let cache = makeTempURL("decay-context-scene")
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let t0: TimeInterval = 1_700_000_000

        // Short-term 24h vs long-term 30d decay:
        // Synced long-term baseline gives "测试" a steady lead (1.3), while a fresh local pick of "侧室"
        // adds short-term hot boost that wins immediately at t0+60s but decays away after 10 days.
        ranker.applySyncedBundle(
            version: 1,
            unigramBoost: ["ceshi": [["测试", 1.3]]],
            contextBigrams: [:],
            now: t0
        )
        ranker.recordLocalCommit(code: "ceshi", text: "侧室", rank: 2, prevText: "", now: t0)
        let candidates = [
            RimeCandidateItem(id: 0, text: "测试", comment: ""),
            RimeCandidateItem(id: 1, text: "侧室", comment: "")
        ]
        // Immediately after commit, short-term boost helps "侧室" win
        let immediate = ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 60)
        XCTAssertEqual(immediate.items.first?.text, "侧室")

        // After 10 days, 24h short-term boost has decayed to ~0 while synced long-term "测试" still dominates
        let later = ranker.rerank(candidates: candidates, code: "ceshi", prevText: "", now: t0 + 10 * 86400)
        XCTAssertEqual(later.items.first?.text, "测试")

        // Multi-word contextNgrams (up to 12 Han chars)
        let liveNow = Date().timeIntervalSince1970
        let longCtx = "人工智能大语言"
        ranker.recordLocalCommit(
            code: "moxing",
            text: "模型",
            rank: 2,
            prevText: "语言",
            prevContext: longCtx,
            now: liveNow
        )
        let ctxTerms = ranker.topNextTerms(after: longCtx, limit: 5, now: liveNow + 1)
        XCTAssertEqual(ctxTerms.first, "模型")
        let predicted = NextWordPredictor.predict(after: longCtx, reranker: ranker, personalized: true, limit: 5)
        XCTAssertEqual(predicted.first, "模型")

        // App-category scene preferences ("code" vs "chat")
        let sceneCandidates = [
            RimeCandidateItem(id: 0, text: "大马", comment: ""),
            RimeCandidateItem(id: 1, text: "代码", comment: "")
        ]
        ranker.applySyncedBundle(
            version: 2,
            unigramBoost: [:],
            contextBigrams: [:],
            sceneUnigrams: [
                "code": ["daima": [["代码", 4.0]]],
                "chat": ["daima": [["大马", 4.0]]]
            ],
            now: t0 + 200
        )
        let codeRank = ranker.rerank(
            candidates: sceneCandidates, code: "daima", prevText: "", appCategory: "code", now: t0 + 201
        )
        let chatRank = ranker.rerank(
            candidates: sceneCandidates, code: "daima", prevText: "", appCategory: "chat", now: t0 + 201
        )
        XCTAssertEqual(codeRank.items.first?.text, "代码")
        XCTAssertEqual(chatRank.items.first?.text, "大马")
    }

    // MARK: - 5. ConsecutivePhraseTracker 3-Segment Chain

    func testConsecutivePhraseTrackerThreeSegmentChainAndNonContiguousGuard() {
        let storage = makeTempURL("phrases")
        defer { try? FileManager.default.removeItem(at: storage) }
        let tracker = ConsecutivePhraseTracker(storageURL: storage)
        var now: TimeInterval = 1_700_000_000

        // Non-contiguous commits separated by timeout (> 8s) or resetChain() must NOT form a phrase
        for _ in 0..<4 {
            _ = tracker.recordCommit(code: "rengong", text: "人工", now: now)
            now += 15.0
            let res1 = tracker.recordCommit(code: "zhineng", text: "智能", now: now)
            XCTAssertTrue(res1.isEmpty)
            tracker.resetChain()
            now += 1.0
            let res2 = tracker.recordCommit(code: "moxing", text: "模型", now: now)
            XCTAssertTrue(res2.isEmpty)
            now += 15.0
        }

        // Contiguous 3-segment chain repeated across decaying timestamps promotes "人工智能模型"
        var lastPromoted: [(code: String, phrase: String)] = []
        for _ in 0..<4 {
            tracker.resetChain()
            _ = tracker.recordCommit(code: "rengong", text: "人工", now: now)
            now += 1.0
            _ = tracker.recordCommit(code: "zhineng", text: "智能", now: now)
            now += 1.0
            lastPromoted = tracker.recordCommit(code: "moxing", text: "模型", now: now)
            now += 20.0
        }
        XCTAssertTrue(
            lastPromoted.contains(where: { $0.code == "rengongzhinengmoxing" && $0.phrase == "人工智能模型" }),
            "Expected 3-segment contiguous chain to promote 人工智能模型, got: \(lastPromoted)"
        )
    }

    // MARK: - 6. Mixed CJK-English Terms & Short ASCII Anti-Hijack

    func testMixedTermsAndShortASCIIAntiHijack() {
        XCTAssertTrue(MixedInputHelper.isValidPersonalTerm("TypeFlow输入法"))
        XCTAssertTrue(MixedInputHelper.hasDeliberateMixedCase("TypeFlow"))
        XCTAssertFalse(MixedInputHelper.hasDeliberateMixedCase("typeflow"))
        let segments = MixedInputHelper.splitMixedSegments("TypeFlow")
        XCTAssertEqual(segments.map(\.text), ["T", "ype", "F", "low"])
        XCTAssertEqual(segments.map(\.isUppercaseRun), [true, false, true, false])

        // Short ASCII guard for <= 3 char codes like tf, ai, go
        XCTAssertTrue(MixedInputHelper.isShortASCIIGuarded(code: "tf", text: "tf"))
        XCTAssertTrue(MixedInputHelper.isShortASCIIGuarded(code: "ai", text: "AI"))
        XCTAssertTrue(MixedInputHelper.isShortASCIIGuarded(code: "go", text: "go"))
        XCTAssertFalse(MixedInputHelper.isShortASCIIGuarded(code: "typeflow", text: "TypeFlow"))
        XCTAssertFalse(MixedInputHelper.isShortASCIIGuarded(code: "ai", text: "AI工具"))

        let cache = makeTempURL("mixed")
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)

        // Mixed CJK-English term is learned and recalled
        ranker.recordLocalCommit(code: "typeflow", text: "TypeFlow输入法", rank: 2, prevText: "")
        let mixedRanked = ranker.rerank(
            candidates: [RimeCandidateItem(id: 0, text: "普通词", comment: "")],
            code: "typeflow",
            prevText: "",
            recallLimit: 2
        )
        XCTAssertEqual(mixedRanked.items.first?.text, "TypeFlow输入法")

        // Short ASCII ("ai" -> "AI") must NOT hijack Chinese Top-1 ("爱") via normal commits
        ranker.recordLocalCommit(code: "ai", text: "AI", rank: 2, prevText: "")
        let aiCandidates = [
            RimeCandidateItem(id: 0, text: "爱", comment: ""),
            RimeCandidateItem(id: 1, text: "AI", comment: "")
        ]
        let guarded = ranker.rerank(candidates: aiCandidates, code: "ai", prevText: "", recallLimit: 2)
        XCTAssertEqual(guarded.items.first?.text, "爱", "Short ASCII must not hijack Chinese Top-1 unless explicitly pinned")

        // Explicit pin overrides short-ASCII guard
        ranker.pinLocal(code: "ai", text: "AI")
        let pinned = ranker.rerank(candidates: aiCandidates, code: "ai", prevText: "", recallLimit: 2)
        XCTAssertEqual(pinned.items.first?.text, "AI")
    }

    // MARK: - 7. TypingMetricsStore Aggregation, Latency, Privacy, and Reset

    func testTypingMetricsStoreAggregationLatencyPrivacyAndReset() throws {
        let storage = makeTempURL("metrics")
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = TypingMetricsStore(storageURL: storage)

        // Record commits across full, initials, and mixed modes
        store.recordCommit(code: "nihao", text: "你好", rank: 1, wasRecalled: false, wasLearned: true, savedKeystrokes: 0)
        store.recordCommit(code: "zjdz", text: "主机地址", rank: 2, wasRecalled: true, wasLearned: true, savedKeystrokes: 4)
        store.recordCommit(code: "TypeFlow", text: "TypeFlow输入法", rank: 1, wasRecalled: false, wasLearned: false, savedKeystrokes: 0)
        store.recordCommit(code: "ceshi", text: "测试", rank: 6, wasRecalled: false, wasLearned: false, savedKeystrokes: 0)

        // Record candidate generation latencies 1.0 ... 20.0 ms
        for i in 1...20 {
            store.recordCandidateGeneration(
                code: i % 2 == 0 ? "zjdz" : "nihao",
                prevText: "敏感上文",
                top1: i == 2 ? "变化词" : "你好",
                latencyMs: Double(i),
                hadInitialsRecall: i % 2 == 0
            )
        }
        store.recordQuickDeleteRetype(wasLearned: true)
        store.recordLearnedCorrectionOrBlock()

        let snap = store.snapshot()
        XCTAssertEqual(snap.totalCommits, 4)
        XCTAssertEqual(snap.top1HitRate, 0.5, accuracy: 0.001)
        XCTAssertEqual(snap.page1HitRate, 0.75, accuracy: 0.001)
        XCTAssertEqual(snap.manualReselectionRate, 0.5, accuracy: 0.001)
        XCTAssertEqual(snap.quickDeleteRetypes, 1)
        XCTAssertEqual(snap.quickDeleteRetypeRate, 0.25, accuracy: 0.001)
        XCTAssertEqual(snap.quickDeletePerThousand, 250.0, accuracy: 0.1)
        XCTAssertGreaterThan(snap.initialsRecallRate, 0.5)
        XCTAssertLessThan(snap.top1StabilityRate, 1.0)
        XCTAssertGreaterThan(snap.mislearningRate, 0.0)
        XCTAssertEqual(snap.latencyP50Ms, 10.0, accuracy: 0.01)
        XCTAssertEqual(snap.latencyP95Ms, 19.0, accuracy: 0.01)
        XCTAssertEqual(snap.savedKeystrokes, 4)
        XCTAssertEqual(snap.byMode[.full]?.commits, 2)
        XCTAssertEqual(snap.byMode[.initials]?.commits, 1)
        XCTAssertEqual(snap.byMode[.mixed]?.commits, 1)

        // Privacy check: persisted JSON must contain ONLY aggregate numeric counters
        let rawJSON = try String(contentsOf: storage, encoding: .utf8)
        for forbidden in ["你好", "主机地址", "TypeFlow", "敏感上文", "变化词", "nihao", "zjdz", "ceshi", "com.apple"] {
            XCTAssertFalse(rawJSON.contains(forbidden), "Metrics JSON must never contain raw content: \(forbidden)")
        }

        // Reset clears all counters and in-memory samples
        store.reset()
        let cleared = store.snapshot()
        XCTAssertEqual(cleared.totalCommits, 0)
        XCTAssertEqual(cleared.top1HitRate, 0)
        XCTAssertEqual(cleared.latencyP50Ms, 0)
        XCTAssertEqual(cleared.latencyP95Ms, 0)
        XCTAssertEqual(cleared.top1StabilityRate, 1.0)
        XCTAssertEqual(cleared.savedKeystrokes, 0)
    }

    // MARK: - Bonus: LearningCenterRow Additive Fields Compatibility

    func testLearningCenterRowDecodesDemotedAndPinnedWithLegacyCompatibility() throws {
        let data = Data("""
            {"items":[
                {"kind":"word","text":"侧室","code":"ceshi","count":5,"score":4.2,"pinned":true,"last_ts":1700000100},
                {"kind":"demoted","text":"测试","code":"ceshi","count":2,"score":0.5,"last_ts":1700000050},
                {"kind":"word","text":"旧记录","code":"jiu","count":1,"score":1.0,"last_ts":1700000000}
            ]}
            """.utf8)
        let rows = try LearningCenterRow.decode(data, section: .word)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].text, "侧室")
        XCTAssertTrue(rows[0].pinned)
        XCTAssertFalse(rows[0].isDemoted)

        XCTAssertEqual(rows[1].text, "测试")
        XCTAssertFalse(rows[1].pinned)
        XCTAssertTrue(rows[1].isDemoted)

        XCTAssertEqual(rows[2].text, "旧记录")
        XCTAssertFalse(rows[2].pinned)
        XCTAssertFalse(rows[2].isDemoted)
    }
}
