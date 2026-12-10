import XCTest
@testable import TypeFlow

final class OfflineTests: XCTestCase {
    func testOfflinePressureAndOverlappingAcknowledgement() {
        var queue = LearningEventQueue<Int>(capacity: 200)
        for i in 0..<100_000 {
            queue.append(i)
            if i.isMultiple(of: 75) {
                // Simulate a disconnected uploader taking a batch and failing before acknowledgement.
                XCTAssertEqual(queue.snapshot().events.last, i)
            }
            XCTAssertLessThanOrEqual(queue.count, 200)
        }
        let retry = queue.snapshot()
        XCTAssertEqual(retry.events, Array(99_800..<100_000))
        for i in 100_000..<100_150 { queue.append(i) }
        queue.acknowledge(through: retry.lastID)
        XCTAssertEqual(queue.snapshot().events, Array(100_000..<100_150))
    }

    @MainActor
    func testOfflineFlushRetriesUntilAcknowledged() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var settings = TypeFlowConfig.default
        settings.enableAutoLexiconSync = true
        settings.hostServerURL = "https://offline.invalid"
        let client = HostSyncClient(session: session)
        client.enqueueLearningEvent(["type": "commit", "text": "词"])
        OfflineProtocol.requests = []
        for _ in 0..<3 { await client.flushLearningEvents(config: settings) }
        XCTAssertEqual(OfflineProtocol.requests.count, 2)
        XCTAssertEqual(OfflineProtocol.requests, Array(repeating: "/v1/learning/events", count: 2))
    }

    func testShortInitialRankingAndLocalLatency() {
        let page = ["我", "我们", "无名", "无", "五"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }
        let engine = LocalCandidateReranker.shared
        let ranked = engine.rerank(candidates: page, code: "wm", prevText: "")
        XCTAssertEqual(ranked.items.first?.text, "我们")
        XCTAssertEqual(ranked.indexMap.first, 1)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<10_000 { _ = engine.rerank(candidates: page, code: "wm", prevText: "") }
        let meanMs = (ProcessInfo.processInfo.systemUptime - start) / 10
        print("Five-candidate rerank mean: \(meanMs) ms")
        XCTAssertLessThan(meanMs, 1)
    }

    func testPrivateFieldsStayLocal() {
        for field in ["123456", "验证码 345678", "test@example.org", "13800138000",
                      "4111 1111 1111 1111", "11010519491231002X", "望京路8号楼",
                      "sk-0123456789abcdefghijkl", "aB1!eF3#gH5$jK7%"] {
            XCTAssertTrue(LocalPrivacyRedactor.isSensitive(text: field), field)
        }
        XCTAssertTrue(LocalPrivacyRedactor.isSensitive(text: "example", contextHint: "密码"))
        XCTAssertFalse(LocalPrivacyRedactor.isSensitive(text: "我们明天见"))
    }

    func testCalculator() {
        XCTAssertEqual(OfflineTools.calculate("2+3*4"), "14")
        XCTAssertEqual(OfflineTools.calculate("-8/2-3"), "-7")
        XCTAssertNil(OfflineTools.calculate("1/0"))
        XCTAssertNil(OfflineTools.calculate("1+"))
    }
}

private final class OfflineProtocol: URLProtocol {
    static var requests: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request.url!.path)
        if Self.requests.count == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        } else {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
