import XCTest
@testable import TypeFlow

final class LearningCenterTests: XCTestCase {
    func testShortLivedContextAndCorrections() {
        var hints = SessionPreferences()
        hints.record(category: "code", code: "di zhi", word: "地址", previous: "主机")
        XCTAssertNil(hints.complete(category: "code", previous: "主机", prefix: "di"))
        hints.record(category: "code", code: "dizhi", word: "地址", previous: "主机")
        XCTAssertEqual(hints.complete(category: "code", previous: "主机", prefix: "di")?.word, "地址")
        XCTAssertNil(hints.complete(category: "chat", previous: "主机", prefix: "di"))
        XCTAssertNil(hints.complete(category: "code", previous: "主机", prefix: "d"))
        XCTAssertNil(hints.complete(category: "code", previous: "主机", prefix: "dizhi"))
        XCTAssertGreaterThan(hints.boost(category: "code", code: "dizhi", word: "地址"), 1)
        XCTAssertEqual(hints.boost(category: "chat", code: "dizhi", word: "地址"), 0)
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let candidates = [RimeCandidateItem(id: 0, text: "抵制", comment: ""),
                          RimeCandidateItem(id: 1, text: "地址", comment: "")]
        func ranked(_ scene: String) -> [Int] {
            ranker.rerank(candidates: candidates, code: "dizhi", prevText: "",
                          sceneBoost: { hints.boost(category: scene, code: "dizhi", word: $0) }).indexMap
        }
        XCTAssertEqual(ranked("code"), [1, 0])
        XCTAssertEqual(ranked("chat"), [0, 1])
        ranker.blockLocalTerm("地址")
        XCTAssertEqual(ranked("code"), [0])
        hints.record(category: "code", code: "dizhi", word: "抵制", previous: "主机")
        XCTAssertEqual(hints.boost(category: "code", code: "dizhi", word: "地址"), 0)
        XCTAssertNil(hints.complete(category: "code", previous: "主机", prefix: "di"))
    }
    func testHostGeneratedLearningRecords() throws {
        guard let directory = ProcessInfo.processInfo.environment["TYPEFLOW_LEARNING_FIXTURES"] else {
            throw XCTSkip("Run Tests/Learning/desktop_contract.py first to compare host responses")
        }
        func sample(_ name: String, _ section: LearningSection) throws -> [LearningCenterRow] {
            let file = URL(fileURLWithPath: directory).appendingPathComponent(name + ".json")
            return try LearningCenterRow.decode(Data(contentsOf: file), section: section)
        }
        let choice = try XCTUnwrap(sample("overview", .word).first)
        XCTAssertEqual(choice.text, "打")
        XCTAssertEqual(choice.count, 2)
        XCTAssertEqual(choice.score, 3)
        XCTAssertEqual(try sample("overview", .device).count, 2)
        XCTAssertEqual(try sample("blocked", .blocked).first?.action, "解除屏蔽")
        XCTAssertEqual(try sample("entries", .entry).first?.code, "ci yu")
        XCTAssertEqual(try sample("memory", .memory).first?.text, "词语")
    }

    func testRecordScopeAndCandidateDisplay() throws {
        let data = Data("""
            {"items":[
                {"kind":"word","text":"打","code":"da","count":4,"score":3.5,"last_ts":1700000000},
                {"kind":"context","text":"打","previous":"准备"},
                {"kind":"blocked","text":"词","code":"ci","expires_at":1900000000}],
             "devices":[{"id":"device-a","last_ts":1700000000}],
             "learned":[{"id":"m","term":"哈基米","wrong":"哈吉米","hits":2}],"pinned":[]}
            """.utf8)
        let word = try XCTUnwrap(LearningCenterRow.decode(data, section: .word).first)
        XCTAssertEqual(word.score, 3.5)
        XCTAssertEqual(word.action, "屏蔽此编码")
        XCTAssertEqual(try LearningCenterRow.decode(data, section: .context).first?.action, "屏蔽整词")
        XCTAssertEqual(try LearningCenterRow.decode(data, section: .blocked).first?.action, "解除屏蔽")
        XCTAssertEqual(try LearningCenterRow.decode(data, section: .memory).first?.detail, "哈吉米 → 哈基米")
        XCTAssertNil(try LearningCenterRow.decode(data, section: .device).first?.action)
        XCTAssertThrowsError(try LearningCenterRow.decode(Data("{}".utf8), section: .word))
    }
}
