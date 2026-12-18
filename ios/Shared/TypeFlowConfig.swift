import CryptoKit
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

public enum KeyboardLayoutMode: String, CaseIterable, Codable, Identifiable {
    case qwerty26
    case t9

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .qwerty26: return "26 键全键盘"
        case .t9: return "九宫格 (T9)"
        }
    }

    public var shortTitle: String {
        switch self {
        case .qwerty26: return "26键"
        case .t9: return "9键"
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

    public var title: String {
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

public struct FuzzyPinyinOptions: Equatable, Hashable {
    public var enabled: Bool
    public var zhChSh: Bool
    public var nasal: Bool
    public var ln: Bool
    public var fh: Bool
    public var rl: Bool
    public var iangUang: Bool

    public init(
        enabled: Bool = true,
        zhChSh: Bool = true,
        nasal: Bool = true,
        ln: Bool = false,
        fh: Bool = false,
        rl: Bool = false,
        iangUang: Bool = false
    ) {
        self.enabled = enabled
        self.zhChSh = zhChSh
        self.nasal = nasal
        self.ln = ln
        self.fh = fh
        self.rl = rl
        self.iangUang = iangUang
    }

    public static let `default` = FuzzyPinyinOptions()
    public static let disabled = FuzzyPinyinOptions(
        enabled: false,
        zhChSh: false,
        nasal: false,
        ln: false,
        fh: false,
        rl: false,
        iangUang: false
    )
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
    public var preserveColloquial: Bool
    public var suppressTrailingPeriod: Bool
    public var addCJKSpacing: Bool
    public var englishAutoCapitalize: Bool
    public var englishAutoSpace: Bool
    public var enableAutoPairPunctuation: Bool
    public var enableMultiCandidates: Bool
    public var enableProgrammerPunctuation: Bool
    public var enableHaptics: Bool
    public var enableKeyClicks: Bool
    public var enableEmojiSuggestions: Bool
    public var enableAdaptiveHitTarget: Bool
    public var enableAdaptiveHitTargetDebugOverlay: Bool
    public var enableLocalPinyin: Bool
    public var keyboardLayout: KeyboardLayoutMode
    public var pinyinScheme: PinyinScheme
    public var enableFuzzyPinyin: Bool
    public var fuzzyZhChSh: Bool
    public var fuzzyNasal: Bool
    public var fuzzyLN: Bool
    public var fuzzyFH: Bool
    public var fuzzyRL: Bool
    public var fuzzyIangUang: Bool
    public var enablePausePreview: Bool
    public var enableAutoPauseTrigger: Bool
    public var autoPauseDelayMs: Double
    public var enableAutoLexiconSync: Bool
    public var enableClipboardSync: Bool
    public var enableLocalLearning: Bool
    public var enableLearningUpload: Bool
    public var enableAIFeedback: Bool
    public var excludedLearningTerms: String
    public var protectedTerms: [String]

    public var fuzzyPinyinOptions: FuzzyPinyinOptions {
        FuzzyPinyinOptions(
            enabled: enableFuzzyPinyin,
            zhChSh: fuzzyZhChSh,
            nasal: fuzzyNasal,
            ln: fuzzyLN,
            fh: fuzzyFH,
            rl: fuzzyRL,
            iangUang: fuzzyIangUang
        )
    }

    public var activeProfileDisplayName: String {
        if selectedProfileID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "跟随主机默认"
        }
        if let found = cachedProfiles.first(where: { $0.id == selectedProfileID }) {
            return found.name
        }
        return selectedProfileID
    }

    public var learningScope: String {
        let base = hostURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data((base + "\0" + token).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public func sameLearningSettings(as other: Self) -> Bool {
        enableLocalLearning == other.enableLocalLearning
            && enableLearningUpload == other.enableLearningUpload
            && enableAIFeedback == other.enableAIFeedback
            && enableAutoLexiconSync == other.enableAutoLexiconSync
            && excludedLearningTerms == other.excludedLearningTerms
    }

    public func permitsLearning(_ fields: [String], context: String = "") -> Bool {
        let terms = Self.parseList(excludedLearningTerms).map { $0.lowercased() }
        let all = fields + [context]
        if all.contains(where: { value in
            let lower = value.lowercased()
            return terms.contains(where: { lower.contains($0) })
        }) {
            return false
        }
        return !LocalPrivacyRedactor.shouldDropEvent(fields: all, contextHint: context)
    }

    public static func parseList(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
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
            hostURL: "https://ime.example.com",
            accessToken: "",
            selectedProfileID: "",
            cachedProfiles: [],
            preserveColloquial: true,
            suppressTrailingPeriod: true,
            addCJKSpacing: true,
            enableAutoPairPunctuation: true,
            enableMultiCandidates: true,
            enableProgrammerPunctuation: false,
            enableHaptics: true,
            enableKeyClicks: true,
            enableEmojiSuggestions: true,
            enableAdaptiveHitTarget: true,
            enableAdaptiveHitTargetDebugOverlay: false,
            enableLocalPinyin: true,
            keyboardLayout: .qwerty26,
            pinyinScheme: .quanpin,
            enableFuzzyPinyin: true,
            fuzzyZhChSh: true,
            fuzzyNasal: true,
            fuzzyLN: false,
            fuzzyFH: false,
            fuzzyRL: false,
            fuzzyIangUang: false,
            enablePausePreview: false,
            enableAutoPauseTrigger: false,
            autoPauseDelayMs: 700,
            enableAutoLexiconSync: true,
            enableClipboardSync: true,
            enableLocalLearning: true,
            enableLearningUpload: false,
            enableAIFeedback: false,
            excludedLearningTerms: "",
            protectedTerms: defaultProtectedTerms
        )
    }

    public init(
        hostURL: String,
        accessToken: String,
        selectedProfileID: String,
        cachedProfiles: [RemoteProfileInfo],
        preserveColloquial: Bool = true,
        suppressTrailingPeriod: Bool = true,
        addCJKSpacing: Bool = true,
        englishAutoCapitalize: Bool = true,
        englishAutoSpace: Bool = true,
        enableAutoPairPunctuation: Bool = true,
        enableMultiCandidates: Bool = true,
        enableProgrammerPunctuation: Bool = false,
        enableHaptics: Bool = true,
        enableKeyClicks: Bool = true,
        enableEmojiSuggestions: Bool = true,
        enableAdaptiveHitTarget: Bool = true,
        enableAdaptiveHitTargetDebugOverlay: Bool = false,
        enableLocalPinyin: Bool = true,
        keyboardLayout: KeyboardLayoutMode = .qwerty26,
        pinyinScheme: PinyinScheme = .quanpin,
        enableFuzzyPinyin: Bool = true,
        fuzzyZhChSh: Bool = true,
        fuzzyNasal: Bool = true,
        fuzzyLN: Bool = false,
        fuzzyFH: Bool = false,
        fuzzyRL: Bool = false,
        fuzzyIangUang: Bool = false,
        enablePausePreview: Bool = false,
        enableAutoPauseTrigger: Bool = false,
        autoPauseDelayMs: Double = 700,
        enableAutoLexiconSync: Bool = true,
        enableClipboardSync: Bool = true,
        enableLocalLearning: Bool = true,
        enableLearningUpload: Bool = false,
        enableAIFeedback: Bool = false,
        excludedLearningTerms: String = "",
        protectedTerms: [String] = TypeFlowConfig.defaultProtectedTerms
    ) {
        self.hostURL = hostURL
        self.accessToken = accessToken
        self.selectedProfileID = selectedProfileID
        self.cachedProfiles = cachedProfiles
        self.preserveColloquial = preserveColloquial
        self.suppressTrailingPeriod = suppressTrailingPeriod
        self.addCJKSpacing = addCJKSpacing
        self.englishAutoCapitalize = englishAutoCapitalize
        self.englishAutoSpace = englishAutoSpace
        self.enableAutoPairPunctuation = enableAutoPairPunctuation
        self.enableMultiCandidates = enableMultiCandidates
        self.enableProgrammerPunctuation = enableProgrammerPunctuation
        self.enableHaptics = enableHaptics
        self.enableKeyClicks = enableKeyClicks
        self.enableEmojiSuggestions = enableEmojiSuggestions
        self.enableAdaptiveHitTarget = enableAdaptiveHitTarget
        self.enableAdaptiveHitTargetDebugOverlay = enableAdaptiveHitTargetDebugOverlay
        self.enableLocalPinyin = enableLocalPinyin
        self.keyboardLayout = keyboardLayout
        self.pinyinScheme = pinyinScheme
        self.enableFuzzyPinyin = enableFuzzyPinyin
        self.fuzzyZhChSh = fuzzyZhChSh
        self.fuzzyNasal = fuzzyNasal
        self.fuzzyLN = fuzzyLN
        self.fuzzyFH = fuzzyFH
        self.fuzzyRL = fuzzyRL
        self.fuzzyIangUang = fuzzyIangUang
        self.enablePausePreview = enablePausePreview
        self.enableAutoPauseTrigger = enableAutoPauseTrigger
        self.autoPauseDelayMs = autoPauseDelayMs
        self.enableAutoLexiconSync = enableAutoLexiconSync
        self.enableClipboardSync = enableClipboardSync
        self.enableLocalLearning = enableLocalLearning
        self.enableLearningUpload = enableLearningUpload
        self.enableAIFeedback = enableAIFeedback
        self.excludedLearningTerms = excludedLearningTerms
        self.protectedTerms = protectedTerms
    }

    enum CodingKeys: String, CodingKey {
        case hostURL, accessToken, selectedProfileID, cachedProfiles
        case preserveColloquial, suppressTrailingPeriod, addCJKSpacing, englishAutoCapitalize, englishAutoSpace, enableAutoPairPunctuation, enableMultiCandidates
        case enableProgrammerPunctuation, enableHaptics, enableKeyClicks, enableEmojiSuggestions, enableAdaptiveHitTarget, enableAdaptiveHitTargetDebugOverlay, enableLocalPinyin, keyboardLayout, pinyinScheme, enableFuzzyPinyin
        case fuzzyZhChSh, fuzzyNasal, fuzzyLN, fuzzyFH, fuzzyRL, fuzzyIangUang
        case enablePausePreview, enableAutoPauseTrigger, autoPauseDelayMs
        case enableAutoLexiconSync, enableClipboardSync, enableLocalLearning, enableLearningUpload, enableAIFeedback
        case excludedLearningTerms, protectedTerms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = TypeFlowConfig.default
        self.hostURL = try c.decodeIfPresent(String.self, forKey: .hostURL) ?? def.hostURL
        self.accessToken = try c.decodeIfPresent(String.self, forKey: .accessToken) ?? def.accessToken
        self.selectedProfileID = try c.decodeIfPresent(String.self, forKey: .selectedProfileID) ?? def.selectedProfileID
        self.cachedProfiles = try c.decodeIfPresent([RemoteProfileInfo].self, forKey: .cachedProfiles) ?? def.cachedProfiles
        self.preserveColloquial = try c.decodeIfPresent(Bool.self, forKey: .preserveColloquial) ?? def.preserveColloquial
        self.suppressTrailingPeriod = try c.decodeIfPresent(Bool.self, forKey: .suppressTrailingPeriod) ?? def.suppressTrailingPeriod
        self.addCJKSpacing = try c.decodeIfPresent(Bool.self, forKey: .addCJKSpacing) ?? def.addCJKSpacing
        self.englishAutoCapitalize = try c.decodeIfPresent(Bool.self, forKey: .englishAutoCapitalize) ?? def.englishAutoCapitalize
        self.englishAutoSpace = try c.decodeIfPresent(Bool.self, forKey: .englishAutoSpace) ?? def.englishAutoSpace
        self.enableAutoPairPunctuation = try c.decodeIfPresent(Bool.self, forKey: .enableAutoPairPunctuation) ?? def.enableAutoPairPunctuation
        self.enableMultiCandidates = try c.decodeIfPresent(Bool.self, forKey: .enableMultiCandidates) ?? def.enableMultiCandidates
        self.enableProgrammerPunctuation = try c.decodeIfPresent(Bool.self, forKey: .enableProgrammerPunctuation) ?? def.enableProgrammerPunctuation
        self.enableHaptics = try c.decodeIfPresent(Bool.self, forKey: .enableHaptics) ?? def.enableHaptics
        self.enableKeyClicks = try c.decodeIfPresent(Bool.self, forKey: .enableKeyClicks) ?? def.enableKeyClicks
        self.enableEmojiSuggestions = try c.decodeIfPresent(Bool.self, forKey: .enableEmojiSuggestions) ?? def.enableEmojiSuggestions
        self.enableAdaptiveHitTarget = try c.decodeIfPresent(Bool.self, forKey: .enableAdaptiveHitTarget) ?? def.enableAdaptiveHitTarget
        self.enableAdaptiveHitTargetDebugOverlay = try c.decodeIfPresent(Bool.self, forKey: .enableAdaptiveHitTargetDebugOverlay) ?? def.enableAdaptiveHitTargetDebugOverlay
        self.enableLocalPinyin = try c.decodeIfPresent(Bool.self, forKey: .enableLocalPinyin) ?? def.enableLocalPinyin
        self.keyboardLayout = try c.decodeIfPresent(KeyboardLayoutMode.self, forKey: .keyboardLayout) ?? def.keyboardLayout
        self.pinyinScheme = try c.decodeIfPresent(PinyinScheme.self, forKey: .pinyinScheme) ?? def.pinyinScheme
        self.enableFuzzyPinyin = try c.decodeIfPresent(Bool.self, forKey: .enableFuzzyPinyin) ?? def.enableFuzzyPinyin
        self.fuzzyZhChSh = try c.decodeIfPresent(Bool.self, forKey: .fuzzyZhChSh) ?? def.fuzzyZhChSh
        self.fuzzyNasal = try c.decodeIfPresent(Bool.self, forKey: .fuzzyNasal) ?? def.fuzzyNasal
        self.fuzzyLN = try c.decodeIfPresent(Bool.self, forKey: .fuzzyLN) ?? def.fuzzyLN
        self.fuzzyFH = try c.decodeIfPresent(Bool.self, forKey: .fuzzyFH) ?? def.fuzzyFH
        self.fuzzyRL = try c.decodeIfPresent(Bool.self, forKey: .fuzzyRL) ?? def.fuzzyRL
        self.fuzzyIangUang = try c.decodeIfPresent(Bool.self, forKey: .fuzzyIangUang) ?? def.fuzzyIangUang
        self.enablePausePreview = try c.decodeIfPresent(Bool.self, forKey: .enablePausePreview) ?? def.enablePausePreview
        self.enableAutoPauseTrigger = try c.decodeIfPresent(Bool.self, forKey: .enableAutoPauseTrigger) ?? def.enableAutoPauseTrigger
        self.autoPauseDelayMs = try c.decodeIfPresent(Double.self, forKey: .autoPauseDelayMs) ?? def.autoPauseDelayMs
        self.enableAutoLexiconSync = try c.decodeIfPresent(Bool.self, forKey: .enableAutoLexiconSync) ?? def.enableAutoLexiconSync
        self.enableClipboardSync = try c.decodeIfPresent(Bool.self, forKey: .enableClipboardSync) ?? true
        self.enableLocalLearning = try c.decodeIfPresent(Bool.self, forKey: .enableLocalLearning) ?? def.enableLocalLearning
        self.enableLearningUpload = try c.decodeIfPresent(Bool.self, forKey: .enableLearningUpload) ?? def.enableLearningUpload
        self.enableAIFeedback = try c.decodeIfPresent(Bool.self, forKey: .enableAIFeedback) ?? def.enableAIFeedback
        self.excludedLearningTerms = try c.decodeIfPresent(String.self, forKey: .excludedLearningTerms) ?? def.excludedLearningTerms
        self.protectedTerms = try c.decodeIfPresent([String].self, forKey: .protectedTerms) ?? def.protectedTerms
    }
}

public enum ShortLearning {
    public static func word(_ text: String, limit: Int = 8) -> Bool {
        (1...limit).contains(text.unicodeScalars.count)
            && text.unicodeScalars.allSatisfy { (0x4e00...0x9fff).contains($0.value) }
    }

    public static func code(_ raw: String) -> String? {
        guard raw.utf8.count <= 48 else { return nil }
        let compact = raw.lowercased().filter { $0 != " " && $0 != "'" }
        guard (1...32).contains(compact.utf8.count), compact.utf8.allSatisfy({ (97...122).contains($0) }) else {
            return nil
        }
        return compact
    }
}

public struct HostTransformTiming {
    public let trigger: TimeInterval
    public let sent: TimeInterval
    public let first: TimeInterval

    public init(trigger: TimeInterval, sent: TimeInterval, first: TimeInterval) {
        self.trigger = trigger
        self.sent = sent
        self.first = first
    }

    public func payload(committedAt: TimeInterval) -> [String: Int] {
        func ms(_ time: TimeInterval) -> Int { Int(max(0, time - trigger) * 1000) }
        return [
            "request_sent_ms": ms(sent),
            "first_token_ms": ms(first),
            "committed_ms": ms(committedAt)
        ]
    }
}

public final class ConfigStore: ObservableObject {
    public static let shared = ConfigStore()

    private let defaultsKey = "com.typeflow.ios.config.v1"
    public let appGroupID: String
    public let isUsingAppGroup: Bool
    public let sharedDataDirectory: URL
    public let defaults: UserDefaults

    @Published public var config: TypeFlowConfig {
        didSet {
            save()
        }
    }

    private init() {
        let configuredGroup = Bundle.main.object(forInfoDictionaryKey: "TypeFlowAppGroupID") as? String
            ?? "group.com.local.typeflow"
        self.appGroupID = configuredGroup

        let fm = FileManager.default
        if let groupDefaults = UserDefaults(suiteName: configuredGroup),
           let groupURL = fm.containerURL(forSecurityApplicationGroupIdentifier: configuredGroup) {
            self.defaults = groupDefaults
            self.isUsingAppGroup = true
            self.sharedDataDirectory = groupURL.appendingPathComponent("TypeFlowData", isDirectory: true)
        } else {
            // Self-signing fallback when App Group entitlement is stripped by sideloading tools
            self.defaults = UserDefaults.standard
            self.isUsingAppGroup = false
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.sharedDataDirectory = appSupport.appendingPathComponent("TypeFlowData", isDirectory: true)
        }
        try? fm.createDirectory(at: sharedDataDirectory, withIntermediateDirectories: true)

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
           let decoded = try? JSONDecoder().decode(TypeFlowConfig.self, from: data), decoded != config {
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
