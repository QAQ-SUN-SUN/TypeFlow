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

    @MainActor
    func testHostDerivedPhraseSyncAndBlock() async throws {
        guard let directory = ProcessInfo.processInfo.environment["TYPEFLOW_LEARNING_FIXTURES"] else {
            throw XCTSkip("Run Tests/Learning/desktop_contract.py first to generate phrase bundles")
        }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [PhraseBundleProtocol.self]
        let session = URLSession(configuration: transport)
        var config = TypeFlowConfig.default
        config.hostServerURL = "https://\(UUID().uuidString).invalid"
        config.enableLearningUpload = false
        let queue = cache.appendingPathExtension("queue")
        let client = HostSyncClient(session: session, config: config, storage: LearningQueueStorage(file: queue),
                                    reranker: ranker)
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: queue)
            AppEnvironment.defaults.removeObject(forKey: "com.local.inputmethod.TypeFlow.bundle.\(config.learningScope)")
        }
        for stage in ["before", "after", "blocked"] {
            let file = URL(fileURLWithPath: directory).appendingPathComponent("phrase_\(stage).json")
            var bundle = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            // Exercise the real sync decoder without writing into the user's Rime installation.
            bundle.removeValue(forKey: "rime_user_dict_yaml")
            bundle.removeValue(forKey: "rime_typo_custom_yaml")
            PhraseBundleProtocol.bundle = try JSONSerialization.data(withJSONObject: bundle)
            await client.syncNow(config: config)
            XCTAssertEqual(ranker.currentVersion, try XCTUnwrap(bundle["version"] as? Int), stage)
            XCTAssertEqual(ranker.isBlocked(text: "主机地址"), stage == "blocked", stage)
            for code in ["zjdz", "zhujidz"] {
                let page = ranker.rerank(candidates: [], code: code, prevText: "", recallLimit: 2)
                XCTAssertEqual(page.items.map(\.text), stage == "after" ? ["主机地址"] : [], "\(stage) \(code)")
            }
        }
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

private final class PhraseBundleProtocol: URLProtocol {
    static var bundle = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let data: Data
        switch url.path {
        case "/v1/learning/bundle": data = Self.bundle
        case "/v1/lexicon/entries": data = Data(#"{"entries":[],"version":0,"count":0}"#.utf8)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
