import Foundation

public enum TransformAction: String, CaseIterable, Codable, Identifiable {
    case convert
    case polish
    case translate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .convert: return "拼音转换"
        case .polish: return "智能润色"
        case .translate: return "中英互译"
        }
    }

    public var shortTitle: String {
        switch self {
        case .convert: return "转"
        case .polish: return "润"
        case .translate: return "译"
        }
    }
}

public struct RemoteProfileInfo: Codable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var provider: String
    public var model: String
    public var configured: Bool

    public init(id: String, name: String, provider: String, model: String, configured: Bool) {
        self.id = id
        self.name = name
        self.provider = provider
        self.model = model
        self.configured = configured
    }
}

public struct TypeFlowConfig: Codable, Equatable {
    public var hostURL: String
    public var accessToken: String
    public var selectedProfileID: String
    public var cachedProfiles: [RemoteProfileInfo]
    public var suppressTrailingPeriod: Bool
    public var addCJKSpacing: Bool
    public var enableMultiCandidates: Bool
    public var enableHaptics: Bool
    public var protectedTerms: [String]

    public var activeProfileDisplayName: String {
        if let found = cachedProfiles.first(where: { $0.id == selectedProfileID }) {
            return found.name
        }
        return selectedProfileID.isEmpty ? "主机默认模型" : selectedProfileID
    }

    public static var defaultProtectedTerms: [String] {
        [
            "API", "SDK", "Git", "PR", "Docker", "Kubernetes", "Swift", "Python", "C#",
            "React", "TypeScript", "JavaScript", "JSON", "YAML", "SQL", "LLM",
            "Claude", "Gemini", "OpenAI", "macOS", "iOS", "Windows", "Xcode", "HTTP", "URL",
            "SSH", "CLI", "MCP", "Bug", "Issue", "Commit", "Branch", "Merge"
        ]
    }

    public static var `default`: TypeFlowConfig {
        TypeFlowConfig(
            hostURL: "http://192.168.1.10:8765",
            accessToken: "",
            selectedProfileID: "",
            cachedProfiles: [],
            suppressTrailingPeriod: true,
            addCJKSpacing: true,
            enableMultiCandidates: true,
            enableHaptics: true,
            protectedTerms: defaultProtectedTerms
        )
    }
}

public final class ConfigStore: ObservableObject {
    public static let shared = ConfigStore()

    private let defaultsKey = "com.typeflow.ios.config.v1"
    public let appGroupID: String
    public let isUsingAppGroup: Bool
    private let defaults: UserDefaults

    @Published public var config: TypeFlowConfig {
        didSet {
            save()
        }
    }

    private init() {
        let configuredGroup = Bundle.main.object(forInfoDictionaryKey: "TypeFlowAppGroupID") as? String
            ?? "group.com.local.typeflow"
        self.appGroupID = configuredGroup

        if let groupDefaults = UserDefaults(suiteName: configuredGroup),
           FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: configuredGroup) != nil {
            self.defaults = groupDefaults
            self.isUsingAppGroup = true
        } else {
            // Self-signing fallback when App Group entitlement is stripped by sideloading tools
            self.defaults = UserDefaults.standard
            self.isUsingAppGroup = false
        }

        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = .default
            save()
        }
    }

    public func reload() {
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data) {
            self.config = decoded
        }
    }

    public func save() {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    public func exportJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config),
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    @discardableResult
    public func importJSON(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data) else {
            return false
        }
        self.config = decoded
        return true
    }
}
