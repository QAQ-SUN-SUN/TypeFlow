import AppKit
import CryptoKit
import Foundation
import Testing
@testable import TypeFlow

struct V091ParityTests {
    @Test func gradientBoostSingleNonTop1OvertakesRankZero() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let page = ["大", "达", "打", "答", "搭"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }

        // Single non_top1 score 1.5 -> effectiveU = min(12.0, 1.5 * 1.45 + 0.8) = 2.975
        // Candidate #2 ("打") base=3.0 + 2.975 = 5.975 > #0 ("大") base=5.0
        ranker.applySyncedBundle(version: 1, unigramBoost: ["da": [["打", 1.5]]], contextBigrams: [:])
        let ranked = ranker.rerank(candidates: page, code: "da", prevText: "")
        #expect(ranked.items.first?.text == "打")
        #expect(ranked.indexMap.first == 2)
    }

    @Test func singleLetterShortcodeOvertakesRankZeroAtThreshold() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let page = ["我", "为", "无", "王", "万"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }

        // uBoost = 1.2 -> effectiveU = 1.2 * 1.45 + 0.8 = 2.54; #2 base 3.0 + 2.54 = 5.54 > #0 base 5.0
        ranker.applySyncedBundle(version: 1, unigramBoost: ["w": [["无", 1.2]]], contextBigrams: [:])
        let ranked = ranker.rerank(candidates: page, code: "w", prevText: "")
        #expect(ranked.items.first?.text == "无")
        #expect(ranked.indexMap.first == 2)

        // Weak signal below 1.2 (0.5 -> 0.4) should NOT overtake rank #0
        ranker.applySyncedBundle(version: 2, unigramBoost: ["w": [["为", 0.5]]], contextBigrams: [:])
        let weak = ranker.rerank(candidates: page, code: "w", prevText: "")
        #expect(weak.items.first?.text == "我")
        #expect(weak.indexMap.first == 0)
    }

    @Test func applySyncedBundleParsesNSNumberIntegersFloatsAndContextBigrams() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let ranker = LocalCandidateReranker(cacheURL: cache)
        let page = ["一", "以", "已"].enumerated().map {
            RimeCandidateItem(id: $0.offset, text: $0.element, comment: "")
        }

        // Integer (Int / NSNumber) scores and boolean rejection
        ranker.applySyncedBundle(
            version: 1,
            unigramBoost: ["yi": [["已", 2], ["以", true], ["一", NSNumber(value: 0)]]],
            contextBigrams: ["可": [["以", NSNumber(value: 2)]]]
        )

        // Integer unigram score 2 -> effectiveU = 3.7, "已" (1+3.7=4.7) overtakes "一" (3.0); boolean on "以" is ignored
        let noPrev = ranker.rerank(candidates: page, code: "yi", prevText: "")
        #expect(noPrev.items.map(\.text) == ["已", "一", "以"])

        // Context bigram "可" -> "以" score 2 -> effectiveB = 2.4; "以" (2+2.4=4.4) beats "一" (3.0)
        let withPrev = ranker.rerank(candidates: page, code: "yi", prevText: "可")
        #expect(withPrev.items.map(\.text) == ["已", "以", "一"])

        // JSONSerialization round-trip produces NSNumber for integer JSON literals
        let jsonData = Data(#"{"unigram_boost":{"yi":[["已",2]]},"context_bigrams":{"可":[["以",1.5]]}}"#.utf8)
        let obj = try #require(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let u = try #require(obj["unigram_boost"] as? [String: [[Any]]])
        let b = try #require(obj["context_bigrams"] as? [String: [[Any]]])
        ranker.applySyncedBundle(version: 2, unigramBoost: u, contextBigrams: b)
        let fromJSON = ranker.rerank(candidates: page, code: "yi", prevText: "可")
        #expect(fromJSON.items.first?.text == "已")
        #expect(fromJSON.items[1].text == "以")
    }

    @Test func configClipboardSyncDefaultAndRoundTrip() throws {
        let decoded = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        #expect(decoded.enableClipboardSync == true)

        var updated = decoded
        updated.enableClipboardSync = false
        let roundTripped = try JSONDecoder().decode(TypeFlowConfig.self, from: JSONEncoder().encode(updated))
        #expect(roundTripped.enableClipboardSync == false)
        #expect(roundTripped == updated)
    }

    @Test func clipboardCryptoRoundTripAndKnownVector() throws {
        // 1. Deterministic cross-platform key derivation (matches SHA-256("typeflow-clipboard-e2ee-v1\n" + secret))
        let trimmedKeyHex = ClipboardCrypto.deriveKey(token: "  my-secret-token  ").withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        }
        #expect(trimmedKeyHex == "b3976aea83bb128ae764a8ab8f395f1bfe66d9d8a90f20bb3944ed88ee736728")

        let emptyKeyHex = ClipboardCrypto.deriveKey(token: "   \n  ").withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        }
        #expect(emptyKeyHex == "9bf4011a427f37ed5a386034b6430764b47b065309ddfb740d2be1f56fe7af96")

        // 2. Deterministic HMAC-SHA256 hex digest
        let sample = "验证码 849201 & sk-abc123456789"
        let mac = ClipboardCrypto.hmacHex(sample, token: "  my-secret-token  ")
        #expect(mac == "198e1031e1f87ef20a792911d3d36181a7e8bc3bbf3f3ef63a4bc4fbf76c7ebe")
        #expect(mac.count == 64)

        // 3. Known-vector AES-256-GCM decryption (nonce[12] || ct || tag[16], nonce = 00..0b, empty AAD)
        let knownVectorB64 = "AAECAwQFBgcICQoLEmTbU8HsF/z/g5YUsvuzJ7v6jyZlgv818wPAfRaxImWYpEl+gcnwFPoEfFbuDKG2Bqs="
        #expect(ClipboardCrypto.decrypt(knownVectorB64, token: "  my-secret-token  ") == sample)
        #expect(ClipboardCrypto.decrypt(knownVectorB64, token: "my-secret-token") == sample)
        #expect(ClipboardCrypto.decrypt(knownVectorB64, token: "wrong-token") == nil)

        // 4. Round-trip encryption/decryption for OTPs, API keys, passwords, Chinese text
        let samples = [
            "您的登录验证码为 849201，请勿泄露",
            "sk-proj-0123456789abcdefghijklmnop",
            "P@ssw0rd!#2026",
            "跨端加密剪贴板测试\n第二行内容"
        ]
        for text in samples {
            let enc1 = try ClipboardCrypto.encrypt(text, token: "test-token")
            let enc2 = try ClipboardCrypto.encrypt(text, token: "test-token")
            #expect(enc1.ciphertext != enc2.ciphertext) // fresh 12-byte random nonce per seal
            #expect(enc1.hash == enc2.hash)
            #expect(enc1.hash == ClipboardCrypto.hmacHex(text, token: "test-token"))
            #expect(ClipboardCrypto.decrypt(enc1.ciphertext, token: "test-token") == text)
            #expect(ClipboardCrypto.decrypt(enc1.ciphertext, token: "other-token") == nil)
        }

        // 5. Tampered or truncated ciphertexts fail cleanly with nil
        var raw = try #require(Data(base64Encoded: knownVectorB64))
        raw[raw.count - 1] ^= 0xFF
        #expect(ClipboardCrypto.decrypt(raw.base64EncodedString(), token: "my-secret-token") == nil)
        #expect(ClipboardCrypto.decrypt(Data(repeating: 0, count: 27).base64EncodedString(), token: "my-secret-token") == nil)
        #expect(ClipboardCrypto.decrypt("not-valid-base64!!!", token: "my-secret-token") == nil)
    }

    @Test func encryptedClipboardWireItemAndListResponseDecoding() throws {
        let token = "wire-token"
        let encrypted = try ClipboardCrypto.encrypt("hello world\nsecond line", token: token)
        let payload = Data("""
        {
          "ok": true,
          "not_modified": false,
          "version": 7,
          "items": [
            {
              "id": "cb_1",
              "enc_v": 1,
              "ciphertext": "\(encrypted.ciphertext)",
              "hash": "\(encrypted.hash)",
              "device_id": "win-dev-1",
              "device_name": "Windows PC",
              "ts": 1700000100,
              "expires_at": 1700086500
            }
          ]
        }
        """.utf8)
        let response = try JSONDecoder().decode(ClipboardListResponse.self, from: payload)
        #expect(response.ok == true)
        #expect(response.not_modified == false)
        #expect(response.version == 7)
        #expect(response.items.count == 1)
        let wireItem = try #require(response.items.first)
        #expect(wireItem.enc_v == 1)
        #expect(wireItem.decrypted(token: "wrong-token") == nil)

        let item = try #require(wireItem.decrypted(token: token))
        #expect(item.id == "cb_1")
        #expect(item.text == "hello world\nsecond line")
        #expect(item.hash == encrypted.hash)
        #expect(item.device_id == "win-dev-1")
        #expect(item.device_name == "Windows PC")
        #expect(item.ts == 1700000100)
        #expect(item.expires_at == 1700086500)
        #expect(item.truncatedSummary(limit: 10) == "hello worl…")
    }

    @Test func fallbackVersionIs102() {
        #expect(UpdateClient.currentAppVersion == "1.0.2")
    }

    @MainActor @Test func clipboardSyncE2EEAndAntiEchoLoop() async throws {
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [ClipboardMockProtocol.self]
        let session = URLSession(configuration: transport)
        defer { session.invalidateAndCancel() }
        ClipboardMockProtocol.reset()

        var config = TypeFlowConfig.default
        config.useHostServer = true
        config.enableClipboardSync = true
        config.hostServerURL = "https://clipboard-test.invalid"
        config.hostAccessToken = "test-token"
        config.excludedLearningTerms = "机密代号"

        let pb = MockPasteboard()
        var nowTs = 1_700_000_100
        let client = ClipboardSyncClient(
            session: session,
            pasteboard: pb,
            configProvider: { config },
            deviceName: "TestMac",
            nowProvider: { nowTs }
        )

        // 1. Transient / auto-generated pasteboard swaps are still skipped without network POST
        pb.simulateExternalCopy("transient temp", types: [.string, NSPasteboard.PasteboardType("org.nspasteboard.TransientType")])
        await client.pollLocalClipboardIfChanged(config: config)
        pb.simulateExternalCopy("auto temp", types: [.string, NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")])
        await client.pollLocalClipboardIfChanged(config: config)
        #expect(ClipboardMockProtocol.requests.isEmpty)

        // 2. Concealed password manager copy, API key, OTP, and excluded learning terms ALL sync E2EE with NO plaintext on wire
        let sensitiveSamples: [(String, [NSPasteboard.PasteboardType])] = [
            ("ConcealedPassword!99", [.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")]),
            ("sk-0123456789abcdefghijkl", [.string]),
            ("您的验证码是 849201", [.string]),
            ("这是机密代号内容", [.string])
        ]
        for (index, sample) in sensitiveSamples.enumerated() {
            pb.simulateExternalCopy(sample.0, types: sample.1)
            await client.pollLocalClipboardIfChanged(config: config)
            #expect(ClipboardMockProtocol.requests.count == index + 1)
            let req = try #require(ClipboardMockProtocol.requests.last)
            #expect(req.method == "POST")
            #expect(req.path == "/v1/clipboard")
            #expect(req.auth == "Bearer test-token")
            #expect(req.clientHeader == "macos-imk")
            // Wire body must contain enc_v == 1 and ciphertext, and NEVER contain plaintext
            #expect(!req.bodyText.contains(sample.0))
            let json = try #require(try JSONSerialization.jsonObject(with: req.bodyData) as? [String: Any])
            #expect(json["enc_v"] as? Int == 1)
            #expect(json["text"] == nil)
            let ciphertext = try #require(json["ciphertext"] as? String)
            let hash = try #require(json["hash"] as? String)
            #expect(ClipboardCrypto.decrypt(ciphertext, token: "test-token") == sample.0)
            #expect(hash == ClipboardCrypto.hmacHex(sample.0, token: "test-token"))
            #expect(client.items.first?.text == sample.0)
        }

        // 3. Remote encrypted item from another device is decrypted & written to local pasteboard without echo loop;
        //    undecryptable item (wrong token) is silently skipped.
        let remotePlain = "来自 Windows 的验证码 654321"
        let remoteEnc = try ClipboardCrypto.encrypt(remotePlain, token: "test-token")
        let wrongTokenEnc = try ClipboardCrypto.encrypt("不可解密旧密文", token: "old-token")
        ClipboardMockProtocol.remoteVersion = 20
        ClipboardMockProtocol.remoteItems = [
            EncryptedClipboardItem(
                id: "remote-bad",
                enc_v: 1,
                ciphertext: wrongTokenEnc.ciphertext,
                hash: wrongTokenEnc.hash,
                device_id: "win-device-99",
                device_name: "Windows",
                ts: nowTs - 5,
                expires_at: nowTs + 86400
            ),
            EncryptedClipboardItem(
                id: "remote-1",
                enc_v: 1,
                ciphertext: remoteEnc.ciphertext,
                hash: remoteEnc.hash,
                device_id: "win-device-99",
                device_name: "Windows",
                ts: nowTs - 10,
                expires_at: nowTs + 86400
            )
        ]
        nowTs += 5
        await client.syncNow(force: false)
        #expect(client.items.count == 1)
        #expect(client.items.first?.id == "remote-1")
        #expect(client.items.first?.text == remotePlain)
        #expect(pb.currentText == remotePlain)
        let countAfterSync = ClipboardMockProtocol.requests.count
        // Subsequent local poll must NOT echo the remote text back to server
        await client.pollLocalClipboardIfChanged(config: config)
        #expect(ClipboardMockProtocol.requests.count == countAfterSync)

        // 4. Delete single item and clear all
        await client.deleteItem("remote-1")
        #expect(client.items.isEmpty)
        await client.clearAll()
        #expect(client.lastStatus == "已清空云端剪贴板")
    }
}

@MainActor
private final class MockPasteboard: ClipboardPasteboardAdapter {
    private(set) var changeCount: Int = 1
    private(set) var types: [NSPasteboard.PasteboardType] = [.string]
    private(set) var currentText: String?

    func readString() -> String? { currentText }

    @discardableResult
    func writeString(_ text: String) -> Int {
        currentText = text
        types = [.string]
        changeCount += 1
        return changeCount
    }

    func simulateExternalCopy(_ text: String, types: [NSPasteboard.PasteboardType] = [.string]) {
        self.currentText = text
        self.types = types
        self.changeCount += 1
    }
}

private final class ClipboardMockProtocol: URLProtocol {
    struct RecordedRequest {
        let method: String
        let path: String
        let auth: String?
        let clientHeader: String?
        let bodyData: Data
        var bodyText: String { String(data: bodyData, encoding: .utf8) ?? "" }
    }

    private static let lock = NSLock()
    static var requests: [RecordedRequest] = []
    static var remoteVersion: Int = 1
    static var remoteItems: [EncryptedClipboardItem] = []

    static func reset() {
        lock.withLock {
            requests.removeAll()
            remoteVersion = 1
            remoteItems.removeAll()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let method = request.httpMethod ?? "GET"

        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = stream.read(&buf, maxLength: 1024)
                if n <= 0 { break }
                bodyData.append(contentsOf: buf.prefix(n))
            }
        }

        let rec = RecordedRequest(
            method: method,
            path: url.path,
            auth: request.value(forHTTPHeaderField: "Authorization"),
            clientHeader: request.value(forHTTPHeaderField: "X-TypeFlow-Client"),
            bodyData: bodyData
        )
        Self.lock.withLock { Self.requests.append(rec) }

        let responseData: Data
        if method == "POST" && url.path == "/v1/clipboard" {
            let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let encV = json["enc_v"] as? Int ?? 1
            let ciphertext = json["ciphertext"] as? String ?? ""
            let hash = json["hash"] as? String ?? ""
            let devId = json["device_id"] as? String ?? ""
            let devName = json["device_name"] as? String ?? ""
            let version = Self.lock.withLock { () -> Int in
                Self.remoteVersion += 1
                let item = EncryptedClipboardItem(
                    id: "cb_pushed_\(Self.remoteVersion)",
                    enc_v: encV,
                    ciphertext: ciphertext,
                    hash: hash,
                    device_id: devId,
                    device_name: devName,
                    ts: 1_700_000_100,
                    expires_at: 1_700_086_500
                )
                Self.remoteItems.insert(item, at: 0)
                return Self.remoteVersion
            }
            let item = Self.lock.withLock { Self.remoteItems.first }
            let pushResp = ClipboardPushResponse(ok: true, version: version, item: item)
            responseData = (try? JSONEncoder().encode(pushResp)) ?? Data()
        } else if method == "GET" && url.path == "/v1/clipboard" {
            let (ver, items) = Self.lock.withLock { (Self.remoteVersion, Self.remoteItems) }
            let listResp = ClipboardListResponse(ok: true, not_modified: false, version: ver, items: items)
            responseData = (try? JSONEncoder().encode(listResp)) ?? Data()
        } else if method == "DELETE" && url.path.hasPrefix("/v1/clipboard/") {
            let id = String(url.path.dropFirst("/v1/clipboard/".count))
            let ver = Self.lock.withLock { () -> Int in
                Self.remoteItems.removeAll { $0.id == id }
                Self.remoteVersion += 1
                return Self.remoteVersion
            }
            responseData = Data("{\"ok\":true,\"version\":\(ver),\"deleted_id\":\"\(id)\"}".utf8)
        } else if method == "DELETE" && url.path == "/v1/clipboard" {
            let (ver, cleared) = Self.lock.withLock { () -> (Int, Int) in
                let count = Self.remoteItems.count
                Self.remoteItems.removeAll()
                Self.remoteVersion += 1
                return (Self.remoteVersion, count)
            }
            responseData = Data("{\"ok\":true,\"version\":\(ver),\"cleared\":\(cleared)}".utf8)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
