import XCTest
import CryptoKit
@testable import TypeFlow

final class HostParityTests: XCTestCase {
    func testCategoriesUseBundleIdentifiers() {
        XCTAssertEqual(MacAppCategory.classify("com.apple.MobileSMS"), "chat")
        XCTAssertEqual(MacAppCategory.classify("com.microsoft.Word"), "document")
        XCTAssertEqual(MacAppCategory.classify("com.jetbrains.intellij"), "code")
        XCTAssertEqual(MacAppCategory.classify("com.apple.Terminal"), "code")
        XCTAssertEqual(MacAppCategory.classify("com.apple.Safari"), "browser")
        XCTAssertEqual(MacAppCategory.classify("com.apple.SafariSomething"), "other")
        XCTAssertEqual(MacAppCategory.classify(nil), "other")
    }

    func testLegacyConfigurationAndHostProfileRoundTrip() throws {
        let decoder = JSONDecoder()
        var config = try decoder.decode(TypeFlowConfig.self, from: Data("{}".utf8))
        XCTAssertTrue(config.cachedHostProfiles.isEmpty)
        XCTAssertEqual(config.hostProfileID, "")
        XCTAssertTrue(config.preserveColloquial)
        let response = Data(#"{"active_profile_id":"p","profiles":[{"id":"p","name":"本机","provider":"openai","model":"local","configured":true,"proxy_mode":"direct"}]}"#.utf8)
        config.cachedHostProfiles = try decoder.decode(HostProfileList.self, from: response).profiles
        config.hostProfileID = "p"
        config.preserveColloquial = false
        XCTAssertEqual(try decoder.decode(TypeFlowConfig.self, from: JSONEncoder().encode(config)), config)
    }

    func testTimingUsesOneMonotonicOrigin() {
        let timing = HostTransformTiming(trigger: 10, sent: 10.125, first: 10.375)
        XCTAssertEqual(timing.payload(committedAt: 10.5), ["request_sent_ms": 125, "first_token_ms": 375, "committed_ms": 500])
    }

    func testCleartextTokenSkipsDefaultRoute() throws {
        let http = try XCTUnwrap(URL(string: "http://example.invalid"))
        let https = try XCTUnwrap(URL(string: "https://example.invalid"))
        XCTAssertFalse(HostLatencyDiagnostics.allowsDefaultRoute(url: http, token: "secret"))
        XCTAssertTrue(HostLatencyDiagnostics.allowsDefaultRoute(url: http, token: ""))
        XCTAssertTrue(HostLatencyDiagnostics.allowsDefaultRoute(url: https, token: "secret"))
    }

    @MainActor
    func testFinalFeedbackAndSensitiveInputGate() async {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [FeedbackFixture.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        var config = TypeFlowConfig.default
        config.hostServerURL = "https://example.invalid"
        config.enableAutoLexiconSync = false
        config.enableAIFeedback = true
        config.enableLearningUpload = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let storage = LearningQueueStorage(file: url, key: SymmetricKey(size: .bits256))
        let sync = HostSyncClient(session: session, config: config, storage: storage)
        FeedbackFixture.clear()
        for (index, reverted, input) in [(0, false, "nihao"), (1, false, "nihao"), (1, true, "nihao"), (0, false, "123456"), (1, false, "这是一整句话不得上传")] {
            let result = LLMStreamResult(candidates: ["你好", "您好"], ttftMs: 250, totalMs: 300,
                requestID: "tf_fixture", timing: HostTransformTiming(trigger: 1, sent: 1.125, first: 1.375))
            await sync.sendFeedback(result: result, original: input, index: index, reverted: reverted,
                                    committedAt: 1.5, bundleID: "com.apple.TextEdit", config: config)
        }
        let queued = try? storage.load(scope: config.learningScope + config.learningQueueID.uuidString)
        XCTAssertEqual(queued?.count, 1)
        XCTAssertEqual(queued?.first?["type"] as? String, "ai_fix")
        XCTAssertEqual(queued?.first?["outcome"] as? String, "accepted_other")
        config.enableAIFeedback = false
        sync.configure(config)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let events = FeedbackFixture.events()
        XCTAssertEqual(events.compactMap { $0["outcome"] as? String }, ["accepted_first", "accepted_other", "reverted"])
        XCTAssertEqual(events.compactMap { $0["accepted"] as? String }, ["你好", "您好", "nihao"])
        for event in events {
            XCTAssertEqual(event["request_id"] as? String, "tf_fixture")
            XCTAssertEqual(event["timing"] as? [String: Int], ["request_sent_ms": 125, "first_token_ms": 375, "committed_ms": 500])
        }
    }

    func testHostStreamParsesDoneIDAndFinalCandidates() async throws {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [HostStreamFixture.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        var config = TypeFlowConfig.default
        config.hostServerURL = "https://example.invalid"
        config.hostAccessToken = "example"
        config.hostProfileID = "p"
        let result = try await LLMClient.shared.streamViaHostServer(input: "nihao", action: .convert,
            config: config, appCategory: "chat", trigger: ProcessInfo.processInfo.systemUptime,
            transport: session) { _ in }
        XCTAssertEqual(result.requestID, "tf_fixture")
        XCTAssertEqual(result.candidates, ["你好", "您好"])
        let timing = try XCTUnwrap(result.timing)
        XCTAssertLessThanOrEqual(timing.sent, timing.first)
    }
}

private final class HostStreamFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path == "/v1/transform",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer example",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/event-stream"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let stream = """
        data: {"type":"delta","candidates":["你"]}

        data: {"type":"done","request_id":"tf_fixture","candidates":["你好","您好"]}

        """
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(stream.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class FeedbackFixture: URLProtocol {
    private static let lock = NSLock()
    private static var recorded: [[String: Any]] = []

    static func clear() { lock.withLock { recorded.removeAll() } }
    static func events() -> [[String: Any]] { lock.withLock { recorded } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: 1024)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        guard let url = request.url, url.path == "/v1/feedback",
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return }
        Self.lock.withLock { Self.recorded.append(payload) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
