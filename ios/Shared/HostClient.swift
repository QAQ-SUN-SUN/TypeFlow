import Foundation

public enum HostClientError: LocalizedError {
    case invalidHostURL
    case sensitiveInput
    case httpError(code: Int, message: String)
    case emptyResponse
    case serverError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHostURL:
            return "无效的主机地址，请检查 https:// 或 http:// 格式"
        case .sensitiveInput:
            return "内容受本地隐私保护"
        case .httpError(let code, let message):
            return "主机请求失败 (HTTP \(code))：\(message.prefix(120))"
        case .emptyResponse:
            return "主机未返回有效结果"
        case .serverError(let msg):
            return msg
        }
    }
}

public struct HostProfilesResponse: Decodable {
    public let active_profile_id: String
    public let profiles: [RemoteProfileInfo]
}

public struct HostStreamResult {
    public let candidates: [String]
    public let ttftMs: Int
    public let totalMs: Int
    public let profileID: String
    public let requestID: String?
    public let timing: HostTransformTiming
}

/// All model calls go exclusively through the user's TypeFlow Host Server.
public final class HostClient {
    public static let shared = HostClient()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg, delegate: HostRedirectPolicy(), delegateQueue: nil)
    }

    public func normalizedBaseURL(_ raw: String) throws -> URL {
        guard let base = HostEndpoint.base(raw) else {
            throw HostClientError.invalidHostURL
        }
        return base
    }

    private func applyAuth(_ request: inout URLRequest, token: String, client: String = "ios-keyboard") {
        request.setValue(client, forHTTPHeaderField: "X-TypeFlow-Client")
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
    }

    public func fetchProfiles(hostURL: String, accessToken: String) async throws -> HostProfilesResponse {
        let base = try normalizedBaseURL(hostURL)
        let url = base.appendingPathComponent("v1/profiles")

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuth(&req, token: accessToken, client: "ios-app")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw HostClientError.emptyResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw HostClientError.httpError(code: http.statusCode, message: msg)
        }
        return try JSONDecoder().decode(HostProfilesResponse.self, from: data)
    }

    public func streamTransform(
        input: String,
        action: TransformAction,
        config: TypeFlowConfig,
        client: String = "ios-keyboard",
        appCategory: String = "other",
        trigger: TimeInterval = ProcessInfo.processInfo.systemUptime,
        transport: URLSession? = nil,
        onPartial: @escaping @Sendable ([String]) -> Void
    ) async throws -> HostStreamResult {
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [input] + config.protectedTerms) else {
            throw HostClientError.sensitiveInput
        }
        let base = try normalizedBaseURL(config.hostURL)
        let url = base.appendingPathComponent("v1/transform")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAuth(&req, token: config.accessToken, client: client)

        var payload: [String: Any] = [
            "text": input,
            "action": action.rawValue,
            "client": client,
            "app_category": appCategory,
            "options": [
                "suppress_trailing_period": config.suppressTrailingPeriod,
                "add_cjk_spacing": config.addCJKSpacing,
                "enable_multi_candidates": config.enableMultiCandidates,
                "preserve_colloquial": config.preserveColloquial,
                "protected_terms": config.protectedTerms
            ]
        ]
        let profileID = config.selectedProfileID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !profileID.isEmpty {
            payload["profile_id"] = profileID
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let start = ProcessInfo.processInfo.systemUptime
        var firstDeltaTime: TimeInterval?

        let (bytes, response) = try await (transport ?? session).bytes(for: req, delegate: HostRedirectPolicy())
        guard let http = response as? HTTPURLResponse else {
            throw HostClientError.emptyResponse
        }
        if !(200...299).contains(http.statusCode) {
            var errBody = ""
            for try await line in bytes.lines {
                errBody += line
                if errBody.count > 300 { break }
            }
            throw HostClientError.httpError(code: http.statusCode, message: errBody)
        }

        var finalCandidates: [String] = []
        var serverTtft = 0
        var serverTotal = 0
        var usedProfileID = profileID
        var requestID: String?

        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonText = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = jsonText.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }

            if type == "error" {
                let msg = obj["message"] as? String ?? "主机返回未知错误"
                throw HostClientError.serverError(msg)
            }

            if type == "delta", let candidates = obj["candidates"] as? [String], !candidates.isEmpty {
                if firstDeltaTime == nil {
                    firstDeltaTime = ProcessInfo.processInfo.systemUptime
                }
                finalCandidates = candidates
                onPartial(candidates)
            } else if type == "done" {
                if let candidates = obj["candidates"] as? [String], !candidates.isEmpty {
                    finalCandidates = candidates
                }
                if let tv = obj["ttft_ms"] as? Int { serverTtft = tv }
                if let tot = obj["total_ms"] as? Int { serverTotal = tot }
                if let pid = obj["profile_id"] as? String { usedProfileID = pid }
                if let rid = obj["request_id"] as? String { requestID = rid }
                break
            }
        }

        guard !finalCandidates.isEmpty else {
            throw HostClientError.emptyResponse
        }

        let end = ProcessInfo.processInfo.systemUptime
        let localTotal = Int((end - start) * 1000)
        let localTtft = Int(((firstDeltaTime ?? end) - start) * 1000)

        return HostStreamResult(
            candidates: finalCandidates,
            ttftMs: serverTtft > 0 ? serverTtft : localTtft,
            totalMs: serverTotal > 0 ? serverTotal : localTotal,
            profileID: usedProfileID,
            requestID: requestID,
            timing: HostTransformTiming(trigger: trigger, sent: start, first: firstDeltaTime ?? end)
        )
    }
}
