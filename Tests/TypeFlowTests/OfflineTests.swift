import XCTest
import CryptoKit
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
    func testOfflineFlushRetriesUntilAcknowledged() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var settings = TypeFlowConfig.default
        settings.enableLearningUpload = true
        settings.enableAutoLexiconSync = false
        settings.enableLocalLearning = false
        settings.hostServerURL = "https://offline.invalid"
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let storage = LearningQueueStorage(file: path, key: SymmetricKey(size: .bits256))
        let client = HostSyncClient(session: session, config: settings, storage: storage)
        client.recordCommit(code: "ci", text: "词", rank: 6, top1: "次", prevText: "", bundleID: "com.apple.TextEdit")
        OfflineProtocol.requests = []
        await client.flushLearningEvents(config: settings)
        let restored = HostSyncClient(session: session, config: settings, storage: storage)
        for _ in 0..<2 { await restored.flushLearningEvents(config: settings) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertEqual(OfflineProtocol.requests.count, 2)
        XCTAssertEqual(OfflineProtocol.requests, Array(repeating: "/v1/learning/events", count: 2))
    }

    @MainActor
    func testPartialAcknowledgementAndHostVersionAreIndependent() async throws {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [PartialAckProtocol.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        var config = TypeFlowConfig.default
        config.enableLearningUpload = true
        config.enableLocalLearning = false
        config.hostServerURL = "https://\(UUID().uuidString).invalid"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let storage = LearningQueueStorage(file: file, key: SymmetricKey(size: .bits256))
        let scope = config.learningScope + config.learningQueueID.uuidString
        let client = HostSyncClient(session: session, config: config, storage: storage)
        for text in ["打", "达"] {
            client.recordCommit(code: "da", text: text, rank: 2, top1: "大", prevText: "", bundleID: "com.test")
        }
        let before = try storage.load(scope: scope).compactMap { $0["event_id"] as? String }
        XCTAssertEqual(before.count, 2)
        PartialAckProtocol.ack = Array(before.prefix(1))
        PartialAckProtocol.since = nil
        await client.syncNow(config: config)
        XCTAssertEqual(PartialAckProtocol.since, "since=0")
        let remaining = try storage.load(scope: scope).compactMap { $0["event_id"] as? String }
        XCTAssertEqual(remaining, Array(before.suffix(1)))
        PartialAckProtocol.ack = remaining
        await client.flushLearningEvents(config: config)
        XCTAssertTrue(try storage.load(scope: scope).isEmpty)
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

    func testSystemSettingsAllowsOnlyLocalComposition() {
        var config = TypeFlowConfig.default
        config.enableLocalLearning = true
        config.enableLearningUpload = true
        for id in ["com.apple.systempreferences", "  com.apple.SystemPreferences\n"] {
            XCTAssertEqual(LocalPrivacyRedactor.inputPolicy(bundleID: id, secureInput: false), .localOnly)
            XCTAssertEqual(LocalPrivacyRedactor.inputPolicy(bundleID: id, secureInput: true), .blocked)
            XCTAssertTrue(LocalPrivacyRedactor.isSensitiveApp(bundleID: id))
            XCTAssertTrue(LocalPrivacyRedactor.shouldDropEvent(fields: ["jianpan", "键盘"], bundleID: id))
            XCTAssertFalse(config.permitsLearning([], bundleID: id)) // Rime private mode
            XCTAssertFalse(config.permitsLearning(["jianpan", "键盘"], bundleID: id))
        }
    }

    func testLocalCompositionStillRespectsSecureInputAndPasswordManagers() {
        for id in ["com.apple.Passwords", "com.apple.KeychainAccess", "com.1password.1password", "com.bitwarden.desktop"] {
            XCTAssertEqual(LocalPrivacyRedactor.inputPolicy(bundleID: id, secureInput: false), .blocked)
        }
        XCTAssertEqual(LocalPrivacyRedactor.inputPolicy(bundleID: "com.apple.TextEdit", secureInput: true), .blocked)
        XCTAssertEqual(LocalPrivacyRedactor.inputPolicy(bundleID: "com.apple.TextEdit", secureInput: false), .standard)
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

private final class PartialAckProtocol: URLProtocol {
    static var ack: [String] = []
    static var since: String?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        var status = 200
        var json: [String: Any] = [:]
        switch url.path {
        case "/v1/learning/events": json = ["acked_ids": Self.ack, "bundle_version": 52]
        case "/v1/learning/bundle":
            Self.since = url.query
            status = 304
        case "/v1/lexicon/entries": json = ["entries": [], "version": 0, "count": 0]
        default: status = 404
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        if status == 200, let data = try? JSONSerialization.data(withJSONObject: json) {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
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
            client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"bundle_version":17}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
