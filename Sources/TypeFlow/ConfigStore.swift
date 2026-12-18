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

public enum PinyinScheme: String, CaseIterable, Codable, Identifiable {
    case quanpin
    case flypy
    case ziranma
    case mspy
    case sogou

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quanpin: return "全拼"
        case .flypy: return "小鹤双拼"
        case .ziranma: return "自然码双拼"
        case .mspy: return "微软双拼"
        case .sogou: return "搜狗双拼"
        }
    }

    public var shortTitle: String {
        switch self {
        case .quanpin: return "全拼"
        case .flypy: return "小鹤"
        case .ziranma: return "自然码"
        case .mspy: return "微软"
        case .sogou: return "搜狗"
        }
    }
}

public struct FuzzyPinyinOptions: Equatable, Codable {
    public var zhChSh: Bool
    public var nasal: Bool
    public var ln: Bool
    public var fh: Bool
    public var rl: Bool
    public var iangUang: Bool

    public static let `default` = FuzzyPinyinOptions(
        zhChSh: true,
        nasal: true,
        ln: false,
        fh: false,
        rl: false,
        iangUang: false
    )

    public init(
        zhChSh: Bool = true,
        nasal: Bool = true,
        ln: Bool = false,
        fh: Bool = false,
        rl: Bool = false,
        iangUang: Bool = false
    ) {
        self.zhChSh = zhChSh
        self.nasal = nasal
        self.ln = ln
        self.fh = fh
        self.rl = rl
        self.iangUang = iangUang
    }
}

public struct HostProfile: Codable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let model: String
    public let configured: Bool
    public var provider: String?
}

struct HostProfileList: Decodable {
    let profiles: [HostProfile]
}

public struct TypeFlowConfig: Codable, Equatable {
    public var profiles: [ModelProfile]
    public var activeProfileID: UUID
    public var convertHotkey: HotkeyOption
    public var enableDoubleTapRightShift: Bool
    public var suppressTrailingPeriod: Bool
    public var addCJKSpacing: Bool
    public var englishAutoSpace = true
    public var englishAutoCapitalize = true
    public var enableMultiCandidates: Bool
    public var candidateAutoHideSeconds: Double
    public var protectedTerms: [String]

    // Stage 2: Local Rime engine + App-Aware Auto-ASCII + Host Sync
    public var enableLocalRime: Bool
    public var pinyinScheme: PinyinScheme = .quanpin
    public var fuzzyZhChSh = true
    public var fuzzyNasal = true
    public var fuzzyLN = false
    public var fuzzyFH = false
    public var fuzzyRL = false
    public var fuzzyIangUang = false
    public var enableEmojiSuggestions = true
    public var enableNextWordPrediction: Bool = true
    public var enableAutoPairPunctuation: Bool = true
    public var enableProgrammerPunctuation: Bool
    public var enableShiftSpaceFullShape: Bool
    public var enableAutoAsciiForDevApps: Bool
    public var asciiAppBundleIDs: [String]
    public var useHostServer: Bool
    public var hostServerURL: String
    public var hostAccessToken: String
    public var cachedHostProfiles: [HostProfile] = []
    public var enableCapsLockTrigger = false
    public var enableCapsLockDoubleTap = false
    public var enableAutoPauseTrigger = false
    public var enableAutoBoundaryTrigger = false
    public var autoPauseDelayMs = 500.0
    public var disableAutoForDevApps = true
    public var preserveColloquial = true
    public var hostProfileID: String
    public var enableAutoLexiconSync: Bool
    public var enableClipboardSync: Bool = true
    public var enableLocalLearning = true
    public var enableLearningUpload = false
    public var enableAIFeedback = false
    public var excludedLearningApps = ""
    public var excludedLearningTerms = ""
    var learningGeneration = UUID()
    var learningQueueID = UUID()

    public var activeProfile: ModelProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? ModelProfile.defaults[0]
    }

    public var fuzzyPinyinOptions: FuzzyPinyinOptions {
        FuzzyPinyinOptions(
            zhChSh: fuzzyZhChSh,
            nasal: fuzzyNasal,
            ln: fuzzyLN,
            fh: fuzzyFH,
            rl: fuzzyRL,
            iangUang: fuzzyIangUang
        )
    }

    public static var defaultAsciiAppBundleIDs: [String] {
        [
            "com.apple.Terminal",
            "com.googlecode.iterm2",
            "dev.warp.Warp-Stable",
            "net.kovidgoyal.kitty",
            "com.mitchellh.ghostty",
            "com.github.wez.wezterm",
            "org.alacritty",
            "com.microsoft.VSCode",
            "com.todesktop.230313mzl4w4u92",
            "com.apple.dt.Xcode",
            "com.jetbrains."
        ]
    }

    public func shouldAutoAscii(bundleID: String?) -> Bool {
        enableAutoAsciiForDevApps && isDeveloperApp(bundleID: bundleID)
    }

    static func parseList(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    var modelLabel: String {
        if !useHostServer { return "本机直连 · " + activeProfile.name }
        return "主机 · " + (cachedHostProfiles.first { $0.id == hostProfileID }?.name ?? "跟随主机默认")
    }

    func isDeveloperApp(bundleID: String?) -> Bool {
        guard let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty else {
            return false
        }
        return asciiAppBundleIDs.contains { pattern in
            let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { return false }
            if p.hasSuffix(".") {
                return bid.hasPrefix(p)
            }
            return bid.caseInsensitiveCompare(p) == .orderedSame
        }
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
            ],
            enableLocalRime: true,
            enableAutoAsciiForDevApps: true,
            asciiAppBundleIDs: defaultAsciiAppBundleIDs,
            useHostServer: false,
            hostServerURL: "http://127.0.0.1:8765",
            hostAccessToken: "",
            hostProfileID: "",
            enableAutoLexiconSync: false
        )
    }

    public init(
        profiles: [ModelProfile],
        activeProfileID: UUID,
        convertHotkey: HotkeyOption,
        enableDoubleTapRightShift: Bool,
        suppressTrailingPeriod: Bool,
        addCJKSpacing: Bool,
        enableMultiCandidates: Bool,
        candidateAutoHideSeconds: Double,
        protectedTerms: [String],
        enableLocalRime: Bool = true,
        enableAutoAsciiForDevApps: Bool = true,
        asciiAppBundleIDs: [String] = TypeFlowConfig.defaultAsciiAppBundleIDs,
        useHostServer: Bool = false,
        hostServerURL: String = "http://127.0.0.1:8765",
        hostAccessToken: String = "",
        hostProfileID: String = "",
        enableAutoLexiconSync: Bool = false,
        enableClipboardSync: Bool = true,
        enableProgrammerPunctuation: Bool = false,
        enableShiftSpaceFullShape: Bool = false,
        enableNextWordPrediction: Bool = true,
        enableAutoPairPunctuation: Bool = true
    ) {
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.convertHotkey = convertHotkey
        self.enableDoubleTapRightShift = enableDoubleTapRightShift
        self.suppressTrailingPeriod = suppressTrailingPeriod
        self.addCJKSpacing = addCJKSpacing
        self.enableMultiCandidates = enableMultiCandidates
        self.candidateAutoHideSeconds = candidateAutoHideSeconds
        self.protectedTerms = protectedTerms
        self.enableLocalRime = enableLocalRime
        self.enableNextWordPrediction = enableNextWordPrediction
        self.enableAutoPairPunctuation = enableAutoPairPunctuation
        self.enableProgrammerPunctuation = enableProgrammerPunctuation
        self.enableShiftSpaceFullShape = enableShiftSpaceFullShape
        self.enableAutoAsciiForDevApps = enableAutoAsciiForDevApps
        self.asciiAppBundleIDs = asciiAppBundleIDs
        self.useHostServer = useHostServer
        self.hostServerURL = hostServerURL
        self.hostAccessToken = hostAccessToken
        self.hostProfileID = hostProfileID
        self.enableAutoLexiconSync = enableAutoLexiconSync
        self.enableClipboardSync = enableClipboardSync
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = TypeFlowConfig.default
        self.profiles = try c.decodeIfPresent([ModelProfile].self, forKey: .profiles) ?? def.profiles
        self.activeProfileID = try c.decodeIfPresent(UUID.self, forKey: .activeProfileID) ?? self.profiles.first?.id ?? def.activeProfileID
        self.convertHotkey = try c.decodeIfPresent(HotkeyOption.self, forKey: .convertHotkey) ?? def.convertHotkey
        self.enableDoubleTapRightShift = try c.decodeIfPresent(Bool.self, forKey: .enableDoubleTapRightShift) ?? def.enableDoubleTapRightShift
        self.suppressTrailingPeriod = try c.decodeIfPresent(Bool.self, forKey: .suppressTrailingPeriod) ?? def.suppressTrailingPeriod
        self.addCJKSpacing = try c.decodeIfPresent(Bool.self, forKey: .addCJKSpacing) ?? def.addCJKSpacing
        self.englishAutoSpace = try c.decodeIfPresent(Bool.self, forKey: .englishAutoSpace) ?? def.englishAutoSpace
        self.englishAutoCapitalize = try c.decodeIfPresent(Bool.self, forKey: .englishAutoCapitalize) ?? def.englishAutoCapitalize
        self.enableMultiCandidates = try c.decodeIfPresent(Bool.self, forKey: .enableMultiCandidates) ?? def.enableMultiCandidates
        self.candidateAutoHideSeconds = try c.decodeIfPresent(Double.self, forKey: .candidateAutoHideSeconds) ?? def.candidateAutoHideSeconds
        self.protectedTerms = try c.decodeIfPresent([String].self, forKey: .protectedTerms) ?? def.protectedTerms
        self.enableLocalRime = try c.decodeIfPresent(Bool.self, forKey: .enableLocalRime) ?? def.enableLocalRime
        self.pinyinScheme = try c.decodeIfPresent(PinyinScheme.self, forKey: .pinyinScheme) ?? .quanpin
        self.fuzzyZhChSh = try c.decodeIfPresent(Bool.self, forKey: .fuzzyZhChSh) ?? true
        self.fuzzyNasal = try c.decodeIfPresent(Bool.self, forKey: .fuzzyNasal) ?? true
        self.fuzzyLN = try c.decodeIfPresent(Bool.self, forKey: .fuzzyLN) ?? false
        self.fuzzyFH = try c.decodeIfPresent(Bool.self, forKey: .fuzzyFH) ?? false
        self.fuzzyRL = try c.decodeIfPresent(Bool.self, forKey: .fuzzyRL) ?? false
        self.fuzzyIangUang = try c.decodeIfPresent(Bool.self, forKey: .fuzzyIangUang) ?? false
        self.enableEmojiSuggestions = try c.decodeIfPresent(Bool.self, forKey: .enableEmojiSuggestions) ?? true
        self.enableNextWordPrediction = try c.decodeIfPresent(Bool.self, forKey: .enableNextWordPrediction) ?? true
        self.enableAutoPairPunctuation = try c.decodeIfPresent(Bool.self, forKey: .enableAutoPairPunctuation) ?? true
        self.enableProgrammerPunctuation = try c.decodeIfPresent(Bool.self, forKey: .enableProgrammerPunctuation) ?? def.enableProgrammerPunctuation
        self.enableShiftSpaceFullShape = try c.decodeIfPresent(Bool.self, forKey: .enableShiftSpaceFullShape) ?? def.enableShiftSpaceFullShape
        self.enableAutoAsciiForDevApps = try c.decodeIfPresent(Bool.self, forKey: .enableAutoAsciiForDevApps) ?? def.enableAutoAsciiForDevApps
        self.asciiAppBundleIDs = try c.decodeIfPresent([String].self, forKey: .asciiAppBundleIDs) ?? def.asciiAppBundleIDs
        self.useHostServer = try c.decodeIfPresent(Bool.self, forKey: .useHostServer) ?? def.useHostServer
        self.hostServerURL = try c.decodeIfPresent(String.self, forKey: .hostServerURL) ?? def.hostServerURL
        self.hostAccessToken = try c.decodeIfPresent(String.self, forKey: .hostAccessToken) ?? def.hostAccessToken
        self.cachedHostProfiles = try c.decodeIfPresent([HostProfile].self, forKey: .cachedHostProfiles) ?? []
        enableCapsLockTrigger = try c.decodeIfPresent(Bool.self, forKey: .enableCapsLockTrigger) ?? false
        enableCapsLockDoubleTap = try c.decodeIfPresent(Bool.self, forKey: .enableCapsLockDoubleTap) ?? false
        enableAutoPauseTrigger = try c.decodeIfPresent(Bool.self, forKey: .enableAutoPauseTrigger) ?? false
        enableAutoBoundaryTrigger = try c.decodeIfPresent(Bool.self, forKey: .enableAutoBoundaryTrigger) ?? false
        autoPauseDelayMs = min(1500, max(250, try c.decodeIfPresent(Double.self, forKey: .autoPauseDelayMs) ?? 500))
        disableAutoForDevApps = try c.decodeIfPresent(Bool.self, forKey: .disableAutoForDevApps) ?? true
        self.preserveColloquial = try c.decodeIfPresent(Bool.self, forKey: .preserveColloquial) ?? true
        self.hostProfileID = try c.decodeIfPresent(String.self, forKey: .hostProfileID) ?? def.hostProfileID
        self.enableAutoLexiconSync = try c.decodeIfPresent(Bool.self, forKey: .enableAutoLexiconSync) ?? def.enableAutoLexiconSync
        self.enableClipboardSync = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardSync) ?? true
        // Older builds bundled uploads with automatic downloads. Require separate opt-in.
        enableLocalLearning = try c.decodeIfPresent(Bool.self, forKey: .enableLocalLearning) ?? true
        enableLearningUpload = try c.decodeIfPresent(Bool.self, forKey: .enableLearningUpload) ?? false
        enableAIFeedback = try c.decodeIfPresent(Bool.self, forKey: .enableAIFeedback) ?? false
        excludedLearningApps = try c.decodeIfPresent(String.self, forKey: .excludedLearningApps) ?? ""
        excludedLearningTerms = try c.decodeIfPresent(String.self, forKey: .excludedLearningTerms) ?? ""
        learningQueueID = try c.decodeIfPresent(UUID.self, forKey: .learningQueueID) ?? UUID()
        learningGeneration = try c.decodeIfPresent(UUID.self, forKey: .learningGeneration) ?? UUID()
    }
}

public final class ConfigStore: ObservableObject {
    public static let shared = ConfigStore()

    private let defaultsKey = "com.local.inputmethod.TypeFlow.config.v1"

    @Published public var config: TypeFlowConfig {
        didSet {
            let hostChanged = oldValue.hostServerURL != config.hostServerURL || oldValue.hostAccessToken != config.hostAccessToken
            if hostChanged {
                config.cachedHostProfiles = []
                config.hostProfileID = ""
            }
            if hostChanged || !config.sameLearningSettings(as: oldValue) {
                if hostChanged || !config.enableLearningUpload || oldValue.excludedLearningApps != config.excludedLearningApps
                    || oldValue.excludedLearningTerms != config.excludedLearningTerms {
                    config.learningQueueID = UUID()
                }
                config.learningGeneration = UUID()
                MainActor.assumeIsolated { HostSyncClient.shared.configure(config) }
            }
            if hostChanged || oldValue.useHostServer != config.useHostServer || oldValue.enableClipboardSync != config.enableClipboardSync {
                let snapshot = config
                if Thread.isMainThread {
                    MainActor.assumeIsolated { ClipboardSyncClient.shared.configure(snapshot) }
                } else {
                    Task { @MainActor in ClipboardSyncClient.shared.configure(snapshot) }
                }
            }
            save()
        }
    }

    private init() {
        if let data = AppEnvironment.defaults.data(forKey: defaultsKey),
           var decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data),
           !decoded.profiles.isEmpty {
            if let legacy = AppEnvironment.defaults.object(forKey: "typeflow.programmerPunctuation") as? Bool,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["enableProgrammerPunctuation"] == nil {
                decoded.enableProgrammerPunctuation = legacy
            }
            self.config = decoded
        } else {
            self.config = .default
            save()
        }
    }

    public func save() {
        if let data = try? JSONEncoder().encode(config) {
            AppEnvironment.defaults.set(data, forKey: defaultsKey)
        }
    }

    public func selectProfile(id: UUID) {
        guard config.profiles.contains(where: { $0.id == id }) else { return }
        config.activeProfileID = id
    }
}
