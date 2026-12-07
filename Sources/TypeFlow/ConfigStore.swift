import Foundation
import AppKit

public enum LLMProviderKind: String, Codable, CaseIterable, Identifiable {
    case openAICompatible = "openai"
    case geminiNative = "gemini"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容 (DeepSeek / Groq / Gemini / Ollama / MLX)"
        case .geminiNative: return "Gemini 原生 API"
        }
    }
}

public struct ModelProfile: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var provider: LLMProviderKind
    public var baseURL: String
    public var apiKey: String
    public var model: String
    public var temperature: Double

    public init(
        id: UUID = UUID(),
        name: String,
        provider: LLMProviderKind,
        baseURL: String,
        apiKey: String = "",
        model: String,
        temperature: Double = 0.1
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.temperature = temperature
    }

    public static var defaults: [ModelProfile] {
        [
            ModelProfile(
                name: "Gemini 2.5 Flash (极速推荐)",
                provider: .openAICompatible,
                baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
                apiKey: "",
                model: "gemini-2.5-flash",
                temperature: 0.1
            ),
            ModelProfile(
                name: "DeepSeek Chat",
                provider: .openAICompatible,
                baseURL: "https://api.deepseek.com/v1",
                apiKey: "",
                model: "deepseek-chat",
                temperature: 0.1
            ),
            ModelProfile(
                name: "Groq (超低延迟)",
                provider: .openAICompatible,
                baseURL: "https://api.groq.com/openai/v1",
                apiKey: "",
                model: "llama-3.3-70b-versatile",
                temperature: 0.1
            ),
            ModelProfile(
                name: "本地 Ollama",
                provider: .openAICompatible,
                baseURL: "http://127.0.0.1:11434/v1",
                apiKey: "ollama",
                model: "qwen2.5:7b",
                temperature: 0.1
            )
        ]
    }
}

public enum HotkeyOption: String, Codable, CaseIterable, Identifiable {
    case optionReturn = "option_return"
    case shiftReturn = "shift_return"
    case controlReturn = "control_return"
    case optionSpace = "option_space"
    case controlBacktick = "control_backtick"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .optionReturn: return "⌥ Option + Return"
        case .shiftReturn: return "⇧ Shift + Return"
        case .controlReturn: return "⌃ Control + Return"
        case .optionSpace: return "⌥ Option + Space"
        case .controlBacktick: return "⌃ Control + `"
        }
    }

    public func matches(event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch self {
        case .optionReturn:
            return flags == [.option] && (event.keyCode == 36 || event.keyCode == 76)
        case .shiftReturn:
            return flags == [.shift] && (event.keyCode == 36 || event.keyCode == 76)
        case .controlReturn:
            return flags == [.control] && (event.keyCode == 36 || event.keyCode == 76)
        case .optionSpace:
            return flags == [.option] && event.keyCode == 49
        case .controlBacktick:
            return flags == [.control] && event.keyCode == 50
        }
    }
}

public struct TypeFlowConfig: Codable, Equatable {
    public var profiles: [ModelProfile]
    public var activeProfileID: UUID
    public var convertHotkey: HotkeyOption
    public var enableDoubleTapRightShift: Bool
    public var suppressTrailingPeriod: Bool
    public var addCJKSpacing: Bool
    public var enableMultiCandidates: Bool
    public var candidateAutoHideSeconds: Double
    public var protectedTerms: [String]

    public var activeProfile: ModelProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? ModelProfile.defaults[0]
    }

    public static var `default`: TypeFlowConfig {
        let defaults = ModelProfile.defaults
        return TypeFlowConfig(
            profiles: defaults,
            activeProfileID: defaults[0].id,
            convertHotkey: .optionReturn,
            enableDoubleTapRightShift: true,
            suppressTrailingPeriod: true,
            addCJKSpacing: true,
            enableMultiCandidates: true,
            candidateAutoHideSeconds: 4.5,
            protectedTerms: [
                "API", "SDK", "Git", "PR", "Docker", "Kubernetes", "Swift", "Python",
                "React", "TypeScript", "JavaScript", "JSON", "YAML", "SQL", "LLM",
                "Claude", "Gemini", "OpenAI", "macOS", "iOS", "Xcode", "HTTP", "URL",
                "SSH", "CLI", "MCP", "Bug", "Issue", "Commit", "Branch", "Merge"
            ]
        )
    }
}

public final class ConfigStore: ObservableObject {
    public static let shared = ConfigStore()

    private let defaultsKey = "com.local.inputmethod.TypeFlow.config.v1"

    @Published public var config: TypeFlowConfig {
        didSet {
            save()
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data),
           !decoded.profiles.isEmpty {
            self.config = decoded
        } else {
            self.config = .default
            save()
        }
    }

    public func save() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    public func selectProfile(id: UUID) {
        guard config.profiles.contains(where: { $0.id == id }) else { return }
        config.activeProfileID = id
    }
}
