import Foundation

public enum TransformAction: String, CaseIterable {
    case convert
    case polish
    case translate

    public var title: String {
        switch self {
        case .convert: return "拼音转换"
        case .polish: return "智能润色"
        case .translate: return "中英互译"
        }
    }
}

public enum PromptEngine {
    public static func systemPrompt(for action: TransformAction, config: TypeFlowConfig) -> String {
        let periodRule = config.suppressTrailingPeriod
            ? "绝对禁止在输出末尾添加句号（。或 .），除非原文本身末尾明确带有句号；句中按需使用逗号、顿号、问号或感叹号即可。"
            : "按自然语境合理使用标点符号。"

        let spacingRule = config.addCJKSpacing
            ? "中文与英文/数字之间加一个半角空格。"
            : "不要刻意在中英文之间插入额外空格。"

        let terms = config.protectedTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")

        let candidateRule: String
        if config.enableMultiCandidates && action == .convert {
            candidateRule = """
            输出格式：
            - 第 1 行直接输出最自然、最准确的主结果。
            - 仅当输入存在真实的同音词或断句歧义时，才在后续最多 2 行各输出 1 个备选结果；若无明显歧义，只输出 1 行。
            - 严禁输出序号、解释、引号或 Markdown 标记。
            """
        } else {
            candidateRule = "只输出最终结果文本本身，严禁输出任何解释、序号、引号或 Markdown 标记。"
        }

        switch action {
        case .convert:
            return """
            你是一个极速中英混输拼音转换引擎。将用户盲打的拉丁字母（含全拼、简拼、连打无空格、轻微拼写错误）转换为自然流畅的简体中文。
            核心规则：
            1. 严格保留英文单词、代码标识符（camelCase/snake_case/kebab-case）、CLI 命令、URL、文件路径、邮箱、数字与缩写，绝不强行汉化。
            2. 优先保留以下保护词表的原样拼写：\(terms)
            3. \(periodRule)
            4. \(spacingRule)
            5. \(candidateRule)
            """

        case .polish:
            return """
            你是一个文字润色助手。在不改变原意和专业术语的前提下，将用户输入润色得更自然、清晰、地道（保持原语言）。
            规则：
            1. 严格保留代码、URL、路径、英文技术词与以下保护词：\(terms)
            2. \(periodRule)
            3. \(spacingRule)
            4. \(candidateRule)
            """

        case .translate:
            return """
            你是一个精准的中英互译引擎：若输入主要是中文（或中文拼音），翻译为地道自然的英文；若输入主要是英文，翻译为地道自然的简体中文。
            规则：
            1. 保留代码、URL、文件路径与专有技术名词（如 \(terms)）。
            2. \(periodRule)
            3. \(spacingRule)
            4. \(candidateRule)
            """
        }
    }

    /// Parse streamed or final raw model output into clean, deduplicated candidates.
    public static func parseCandidates(
        rawOutput: String,
        originalInput: String,
        config: TypeFlowConfig
    ) -> [String] {
        let lines = rawOutput
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { cleanCandidate(String($0), originalInput: originalInput, config: config) }
            .filter { !$0.isEmpty }

        var seen = Set<String>()
        var result: [String] = []
        for line in lines {
            if seen.insert(line).inserted {
                result.append(line)
            }
            if result.count >= 4 {
                break
            }
        }
        return result
    }

    public static func cleanCandidate(
        _ text: String,
        originalInput: String,
        config: TypeFlowConfig
    ) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip accidental code fences
        if s.hasPrefix("```") && s.hasSuffix("```") {
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Strip accidental list prefix like "1. " or "- " if original didn't have it
        if !originalInput.trimmingCharacters(in: .whitespaces).hasPrefix("1.") {
            if let range = s.range(of: #"^(?:[1-4][\.\)、]\s+|-\s+)"#, options: .regularExpression) {
                s.removeSubrange(range)
            }
        }

        // Deterministic guard: strip trailing period if user disabled trailing periods
        if config.suppressTrailingPeriod {
            let trimmedOriginal = originalInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let originalEndedWithPeriod = trimmedOriginal.hasSuffix("。") || trimmedOriginal.hasSuffix(".")

            if !originalEndedWithPeriod {
                while s.hasSuffix("。") {
                    s.removeLast()
                }
                // Strip single trailing ASCII period unless it's ellipsis "..." or looks like domain/file/version
                if s.hasSuffix(".") && !s.hasSuffix("...") {
                    let withoutDot = String(s.dropLast())
                    if let lastChar = withoutDot.last, !lastChar.isNumber {
                        s = withoutDot
                    }
                }
            }
        }

        return s.trimmingCharacters(in: .whitespaces)
    }
}
