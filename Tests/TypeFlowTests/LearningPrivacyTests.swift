import CryptoKit
import XCTest
@testable import TypeFlow

final class LearningPrivacyTests: XCTestCase {
    func testLegacyConsentAndExclusions() throws {
        for enabled in [false, true] {
            let json = Data("{\"enableAutoLexiconSync\":\(enabled)}".utf8)
            var settings = try JSONDecoder().decode(TypeFlowConfig.self, from: json)
            XCTAssertEqual(settings.enableAutoLexiconSync, enabled)
            XCTAssertTrue(settings.enableLocalLearning)
            XCTAssertFalse(settings.enableLearningUpload)
            XCTAssertFalse(settings.enableAIFeedback)
            settings.excludedLearningApps = "com.apple.TextEdit， com.private."
            settings.excludedLearningTerms = "保密,私事"
            XCTAssertFalse(settings.permitsLearning(["普通"], bundleID: "COM.APPLE.TEXTEDIT"))
            XCTAssertFalse(settings.permitsLearning(["普通"], bundleID: "com.private.foo"))
            XCTAssertFalse(settings.permitsLearning(["普通"], context: "这是私事", bundleID: "com.test"))
            XCTAssertFalse(settings.permitsLearning(["保密协议"], bundleID: "com.test"))
            XCTAssertTrue(settings.permitsLearning(["普通"], bundleID: "com.test"))
        }
        XCTAssertFalse(TypeFlowConfig.default.enableAutoLexiconSync)
    }

    func testLocalDiffAndDisplayedRank() throws {
        XCTAssertEqual(ShortLearning.rank(page: 0, pageSize: 5, displayIndex: 1), 2)
        XCTAssertEqual(ShortLearning.rank(page: 1, pageSize: 5, displayIndex: 0), 6)
        XCTAssertEqual(ShortLearning.rank(page: 2, pageSize: 5, displayIndex: 3), 14)
        let draft = try XCTUnwrap(RetypeDraft(text: "请帮我看看主机地住是否可用", code: "qing bang wo kan kan zhu ji di zhu shi fou ke yong"))
        let final = try XCTUnwrap(RetypeDraft(text: "请帮我看看主机地址是否可用", code: "qing bang wo kan kan zhu ji di zhi shi fou ke yong"))
        XCTAssertEqual(RetypeCorrection.extract(from: draft, final: final),
                       RetypeCorrection(wrong: "zhu", right: "zhi", text: "址"))
        XCTAssertNil(RetypeCorrection.extract(from: draft, final: draft))
        let rewrite = try XCTUnwrap(RetypeDraft(text: "今天晴天", code: "jin tian qing tian"))
        XCTAssertNil(RetypeCorrection.extract(from: draft, final: rewrite))
        for wrong in ["zhujidizhu", "zhujidizhii", "zhujidzihi", "zhujidzhi"] {
            XCTAssertTrue(ShortLearning.typo(wrong, "zhujidizhi"), wrong)
        }
        XCTAssertFalse(ShortLearning.typo("zhujidiza", "zhujidizhi"))
    }

    func testLocalScoreSurvivesRestartUntilReturnedWithoutAddingTwice() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let ranker = LocalCandidateReranker(cacheURL: url)
        let page = ["大", "达", "打"].enumerated().map { RimeCandidateItem(id: $0.offset, text: $0.element, comment: "") }
        for _ in 0..<2 { ranker.recordLocalCommit(code: "da", text: "打", rank: 3, prevText: "") }
        ranker.applySyncedBundle(version: 2, unigramBoost: [:], contextBigrams: [:])
        let restored = LocalCandidateReranker(cacheURL: url)
        XCTAssertEqual(restored.rerank(candidates: page, code: "da", prevText: "").indexMap, [2, 0, 1])
        for version in 3...4 {
            restored.applySyncedBundle(version: version, unigramBoost: ["da": [["打", 3.0]]], contextBigrams: [:])
            XCTAssertEqual(restored.rerank(candidates: page, code: "da", prevText: "").indexMap, [2, 0, 1])
        }
        restored.applySyncedBundle(version: 5, unigramBoost: [:], contextBigrams: [:])
        XCTAssertEqual(restored.rerank(candidates: page, code: "da", prevText: "").indexMap, [0, 1, 2])
    }

    @MainActor
    func testSealedQueueAndRevocation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("queue")
        let storage = LearningQueueStorage(file: url, key: SymmetricKey(size: .bits256))
        var settings = TypeFlowConfig.default
        settings.enableLocalLearning = false
        settings.enableLearningUpload = true
        settings.excludedLearningApps = "com.hidden"
        settings.excludedLearningTerms = "禁止"
        let scope = settings.learningScope + settings.learningQueueID.uuidString
        let ranker = LocalCandidateReranker(cacheURL: dir.appendingPathComponent("learning-\(settings.learningScope).json"))
        let sync = HostSyncClient(config: settings, storage: storage, reranker: ranker)
        let long = "这是一整句话不得上传"
        sync.recordCommit(code: "juz i", text: long, rank: 1, top1: "", prevText: "", bundleID: "com.test")
        sync.recordCommit(code: "jinzhi", text: "禁止", rank: 1, top1: "", prevText: "", bundleID: "com.test")
        sync.recordCommit(code: "hao", text: "好", rank: 1, top1: "", prevText: "", bundleID: "com.hidden")
        sync.recordRetype(abandonedCode: "zhujidizhu", finalCode: "zhujidizhi", finalText: long, prevText: "", bundleID: "com.test")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        sync.recordCommit(code: "zhang", text: "张", rank: 6, top1: long, prevText: long, bundleID: "com.apple.TextEdit")
        sync.recordTrimCommit(originalCode: "ci yu", originalText: "词语", keptText: "语", deletedCount: 1,
                              prevText: "", bundleID: "com.test", keepLast: true)
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("zhang".utf8)))
        XCTAssertThrowsError(try storage.load(scope: "another-host"))
        let events = try storage.load(scope: scope)
        XCTAssertEqual(events.count, 2)
        let first = try XCTUnwrap(events.first)
        XCTAssertEqual(first["rank"] as? Int, 6)
        XCTAssertEqual(first["app_category"] as? String, "document")
        XCTAssertEqual(first["top1"] as? String, "")
        XCTAssertEqual(first["prev_text"] as? String, "")
        XCTAssertEqual(events.last?["edge"] as? String, "last")
        XCTAssertFalse(String(describing: events).contains("com.apple.TextEdit"))
        XCTAssertEqual(Set(events.compactMap { UUID(uuidString: $0["event_id"] as? String ?? "") }).count, 2)

        settings.enableLearningUpload = false
        sync.configure(settings)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        settings.enableLearningUpload = true
        sync.configure(settings)
        XCTAssertTrue(try storage.load(scope: scope).isEmpty)
        sync.recordCommit(code: "hao", text: "好", rank: 2, top1: "", prevText: "", bundleID: "com.test")
        ranker.applySyncedBundle(version: 8, unigramBoost: [:], contextBigrams: [:])
        ranker.blockLocalTerm("好")
        settings.hostServerURL = "https://other.invalid"
        sync.configure(settings)
        XCTAssertEqual(ranker.currentVersion, 0)
        XCTAssertFalse(ranker.isBlocked(text: "好"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
