import Foundation

/// iOS 端跨平台统一更新检查响应模型（对应主机 GET /v1/updates/check?platform=ios）
/// 预留给 TypeFlowApp 设置页检测新版本 IPA 与 AltStore / SideStore 自动更新源。
public struct TypeFlowUpdateAsset: Decodable {
    public let name: String?
    public let url: String?
    public let sha256: String?
    public let size: Int64?
}

public struct TypeFlowUpdateCheckResult: Decodable {
    public let enabled: Bool
    public let platform: String
    public let arch: String?
    public let channel: String?
    public let currentVersion: String
    public let latestVersion: String
    public let hasUpdate: Bool
    public let mandatory: Bool
    public let minSupportedVersion: String?
    public let releaseTag: String?
    public let releaseURL: String?
    public let releaseNotes: String?
    public let publishedAt: String?
    public let installStrategy: String?
    public let downloadURL: String?
    public let sha256: String?
    public let altstoreSourceURL: String?
    public let source: String?
    public let assets: [String: TypeFlowUpdateAsset?]?

    enum CodingKeys: String, CodingKey {
        case enabled
        case platform
        case arch
        case channel
        case currentVersion = "current_version"
        case latestVersion = "latest_version"
        case hasUpdate = "has_update"
        case mandatory
        case minSupportedVersion = "min_supported_version"
        case releaseTag = "release_tag"
        case releaseURL = "release_url"
        case releaseNotes = "release_notes"
        case publishedAt = "published_at"
        case installStrategy = "install_strategy"
        case downloadURL = "download_url"
        case sha256
        case altstoreSourceURL = "altstore_source_url"
        case source
        case assets
    }
}

/// iOS 宿主 App 预留更新检查客户端（键盘扩展沙盒无需调用，由主 App 触发）
public final class UpdateClient {
    public static let shared = UpdateClient()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: cfg)
    }

    public static var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
    }

    public func checkForUpdates(
        hostURL: String,
        accessToken: String = "",
        currentVersion: String = UpdateClient.currentAppVersion,
        channel: String = "stable",
        force: Bool = false
    ) async throws -> TypeFlowUpdateCheckResult {
        let trimmed = hostURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            throw HostClientError.invalidHostURL
        }
        let base = (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) ? trimmed : "http://\(trimmed)"

        var components = URLComponents(string: "\(base)/v1/updates/check")
        components?.queryItems = [
            URLQueryItem(name: "platform", value: "ios"),
            URLQueryItem(name: "arch", value: "arm64"),
            URLQueryItem(name: "current_version", value: currentVersion),
            URLQueryItem(name: "channel", value: channel),
            URLQueryItem(name: "force", value: force ? "true" : "false")
        ]

        guard let url = components?.url else {
            throw HostClientError.invalidHostURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HostClientError.emptyResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw HostClientError.httpError(code: http.statusCode, message: msg)
        }
        return try JSONDecoder().decode(TypeFlowUpdateCheckResult.self, from: data)
    }
}
