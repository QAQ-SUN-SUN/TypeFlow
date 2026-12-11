import Foundation

public enum LLMError: LocalizedError {
    case sensitiveInput
    case missingAPIKey
    case invalidURL(String)
    case httpError(statusCode: Int, body: String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .sensitiveInput: return "内容受本地隐私保护"
        case .missingAPIKey:
            return "未配置 API Key，请在 TypeFlow 偏好设置中填写"
        case .invalidURL(let url):
            return "无效的 API 地址：\(url)"
        case .httpError(let code, let body):
            let preview = body.prefix(160)
            return "API 请求失败 (HTTP \(code))：\(preview)"
        case .emptyResponse:
            return "模型未返回有效文本"
        }
    }
}

public struct LLMStreamResult {
    public let candidates: [String]
    public let ttftMs: Int
    public let totalMs: Int
    var requestID: String? = nil
    var timing: HostTransformTiming? = nil
}

public final class LLMClient {
    public static let shared = LLMClient()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    public func streamTransform(
        input: String,
        action: TransformAction,
        config: TypeFlowConfig,
        bundleID: String? = nil,
        trigger: TimeInterval = ProcessInfo.processInfo.systemUptime,
        onPartial: @escaping @Sendable ([String]) -> Void
    ) async throws -> LLMStreamResult {
        guard !LocalPrivacyRedactor.shouldDropEvent(fields: [input] + config.protectedTerms, bundleID: bundleID) else { throw LLMError.sensitiveInput }
        if config.useHostServer && !config.hostServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try await streamViaHostServer(input: input, action: action, config: config, appCategory: MacAppCategory.classify(bundleID), trigger: trigger, onPartial: onPartial)
        }

        let profile = config.activeProfile
        let isLocal = profile.baseURL.contains("127.0.0.1") || profile.baseURL.contains("localhost")
        if !isLocal && profile.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LLMError.missingAPIKey
        }

        let start = CFAbsoluteTimeGetCurrent()
        var firstTokenTime: CFAbsoluteTime?
        var accumulated = ""

        let request = try buildRequest(input: input, action: action, config: config, profile: profile)
        let (bytes, response) = try await session.bytes(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw LLMError.emptyResponse
        }

        if !(200...299).contains(http.statusCode) {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line
                if errorBody.count > 400 { break }
            }
            throw LLMError.httpError(statusCode: http.statusCode, body: errorBody)
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8) else { continue }

            if let delta = extractDelta(from: data, provider: profile.provider), !delta.isEmpty {
                if firstTokenTime == nil {
                    firstTokenTime = CFAbsoluteTimeGetCurrent()
                }
                accumulated += delta
                let partials = PromptEngine.parseCandidates(
                    rawOutput: accumulated,
                    originalInput: input,
                    config: config
                )
                if !partials.isEmpty {
                    onPartial(partials)
                }
            }
        }

        let end = CFAbsoluteTimeGetCurrent()
        let finalCandidates = PromptEngine.parseCandidates(
            rawOutput: accumulated,
            originalInput: input,
            config: config
        )

        guard !finalCandidates.isEmpty else {
            throw LLMError.emptyResponse
        }

        let ttftMs = Int(((firstTokenTime ?? end) - start) * 1000)
        let totalMs = Int((end - start) * 1000)
        return LLMStreamResult(candidates: finalCandidates, ttftMs: ttftMs, totalMs: totalMs)
    }

    func streamViaHostServer(
        input: String,
        action: TransformAction,
        config: TypeFlowConfig,
        appCategory: String,
        trigger: TimeInterval,
        client: String = "macos-imk",
        transport: URLSession? = nil,
        onPartial: @escaping @Sendable ([String]) -> Void
    ) async throws -> LLMStreamResult {
        let base = config.hostServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        let endpoint = "\(base)/v1/transform"
        guard let url = URL(string: endpoint) else {
            throw LLMError.invalidURL(endpoint)
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(client, forHTTPHeaderField: "X-TypeFlow-Client")
        let token = config.hostAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        var body: [String: Any] = [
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
        let hostProfile = config.hostProfileID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostProfile.isEmpty {
            body["profile_id"] = hostProfile
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let start = ProcessInfo.processInfo.systemUptime
        var firstTokenTime: CFAbsoluteTime?
        var requestID: String?
        var finalCandidates: [String] = []

        let (bytes, response) = try await (transport ?? session).bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.emptyResponse
        }
        if !(200...299).contains(http.statusCode) {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line
                if errorBody.count > 400 { break }
            }
            throw LLMError.httpError(statusCode: http.statusCode, body: errorBody)
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { continue }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }

            if type == "delta", let cands = obj["candidates"] as? [String], !cands.isEmpty {
                if firstTokenTime == nil { firstTokenTime = ProcessInfo.processInfo.systemUptime }
                finalCandidates = cands
                onPartial(cands)
            } else if type == "done", let cands = obj["candidates"] as? [String], !cands.isEmpty {
                finalCandidates = cands
                requestID = obj["request_id"] as? String
                break
            } else if type == "error" {
                let msg = obj["message"] as? String ?? "主机处理异常"
                throw LLMError.httpError(statusCode: 500, body: msg)
            }
        }

        guard !finalCandidates.isEmpty else {
            throw LLMError.emptyResponse
        }
        let end = ProcessInfo.processInfo.systemUptime
        let ttftMs = Int(((firstTokenTime ?? end) - start) * 1000)
        let totalMs = Int((end - start) * 1000)
        return LLMStreamResult(candidates: finalCandidates, ttftMs: ttftMs, totalMs: totalMs, requestID: requestID,
                               timing: HostTransformTiming(trigger: trigger, sent: start, first: firstTokenTime ?? end))
    }

    private func buildRequest(
        input: String,
        action: TransformAction,
        config: TypeFlowConfig,
        profile: ModelProfile
    ) throws -> URLRequest {
        let systemPrompt = PromptEngine.systemPrompt(for: action, config: config)
        let base = profile.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

        switch profile.provider {
        case .openAICompatible:
            let endpoint = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
            guard let url = URL(string: endpoint) else {
                throw LLMError.invalidURL(endpoint)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !profile.apiKey.isEmpty {
                req.setValue("Bearer \(profile.apiKey)", forHTTPHeaderField: "Authorization")
            }

            let body: [String: Any] = [
                "model": profile.model,
                "stream": true,
                "temperature": profile.temperature,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": input]
                ]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req

        case .geminiNative:
            let endpoint = "\(base)/models/\(profile.model):streamGenerateContent?alt=sse&key=\(profile.apiKey)"
            guard let url = URL(string: endpoint) else {
                throw LLMError.invalidURL(endpoint)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let body: [String: Any] = [
                "system_instruction": [
                    "parts": [["text": systemPrompt]]
                ],
                "contents": [
                    [
                        "role": "user",
                        "parts": [["text": input]]
                    ]
                ],
                "generationConfig": [
                    "temperature": profile.temperature
                ]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            return req
        }
    }

    private func extractDelta(from data: Data, provider: LLMProviderKind) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        switch provider {
        case .openAICompatible:
            guard let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let delta = first["delta"] as? [String: Any],
                  let content = delta["content"] as? String else {
                return nil
            }
            return content

        case .geminiNative:
            guard let candidates = obj["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let content = first["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String else {
                return nil
            }
            return text
        }
    }
}
