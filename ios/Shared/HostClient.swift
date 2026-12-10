import Foundation

public enum HostClientError: LocalizedError {
    case invalidHostURL
    case httpError(code: Int, message: String)
    case emptyResponse
    case serverError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHostURL:
            return "无效的主机地址，请在 TypeFlow 中配置"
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
        self.session = URLSession(configuration: cfg)
    }

    private func normalizedBaseURL(_ raw: String) throws -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { throw HostClientError.invalidHostURL }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        guard URL(string: trimmed) != nil else { throw HostClientError.invalidHostURL }
        return trimmed
    }

    private func applyAuth(_ request: inout URLRequest, token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
    }

    public func fetchProfiles(hostURL: String, accessToken: String) async throws -> HostProfilesResponse {
        let base = try normalizedBaseURL(hostURL)
        guard let url = URL(string: "\(base)/v1/profiles") else {
            throw HostClientError.invalidHostURL
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyAuth(&req, token: accessToken)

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
        onPartial: @escaping @Sendable ([String]) -> Void
    ) async throws -> HostStreamResult {
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [input] + config.protectedTerms, contextHint: input) else {
            throw HostClientError.serverError("内容受本地隐私保护")
        }
        let base = try normalizedBaseURL(config.hostURL)
        guard let url = URL(string: "\(base)/v1/transform") else {
            throw HostClientError.invalidHostURL
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuth(&req, token: config.accessToken)

        var payload: [String: Any] = [
            "text": input,
            "action": action.rawValue,
            "options": [
                "suppress_trailing_period": config.suppressTrailingPeriod,
                "add_cjk_spacing": config.addCJKSpacing,
                "enable_multi_candidates": config.enableMultiCandidates,
                "protected_terms": config.protectedTerms
            ]
        ]
        if !config.selectedProfileID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["profile_id"] = config.selectedProfileID
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let start = CFAbsoluteTimeGetCurrent()
        var firstDeltaTime: CFAbsoluteTime?

        let (bytes, response) = try await session.bytes(for: req)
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
        var usedProfileID = config.selectedProfileID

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
                    firstDeltaTime = CFAbsoluteTimeGetCurrent()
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
                break
            }
        }

        guard !finalCandidates.isEmpty else {
            throw HostClientError.emptyResponse
        }

        let localTotal = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        let localTtft = firstDeltaTime.map { Int(($0 - start) * 1000) } ?? localTotal

        return HostStreamResult(
            candidates: finalCandidates,
            ttftMs: serverTtft > 0 ? serverTtft : localTtft,
            totalMs: serverTotal > 0 ? serverTotal : localTotal,
            profileID: usedProfileID
        )
    }
}
