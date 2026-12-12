import XCTest
@testable import TypeFlow

final class LearningCenterTests: XCTestCase {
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
