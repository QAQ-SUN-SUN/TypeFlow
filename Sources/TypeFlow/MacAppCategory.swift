import Foundation

enum MacAppCategory {
    static func classify(_ bundleID: String?) -> String {
        let id = bundleID?.lowercased() ?? ""
        if TypeFlowConfig.defaultAsciiAppBundleIDs.contains(where: {
            let pattern = $0.lowercased()
            return pattern.hasSuffix(".") ? id.hasPrefix(pattern) : id == pattern
        }) { return "code" }
        switch id {
        case "com.apple.mobilesms", "com.tencent.xinwechat", "com.tencent.qq", "com.hnc.discord",
             "com.tinyspeck.slackmacgap", "ru.keepcoder.telegram", "com.microsoft.teams2": return "chat"
        case "com.apple.iwork.pages", "com.apple.textedit", "com.apple.notes", "com.microsoft.word",
             "md.obsidian", "notion.id": return "document"
        case "com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac",
             "com.brave.browser", "company.thebrowser.browser": return "browser"
        default: return "other"
        }
    }
}

struct HostTransformTiming {
    let trigger: TimeInterval
    let sent: TimeInterval
    let first: TimeInterval

    func payload(committedAt: TimeInterval) -> [String: Int] {
        func milliseconds(_ time: TimeInterval) -> Int { Int(max(0, time - trigger) * 1000) }
        return ["request_sent_ms": milliseconds(sent), "first_token_ms": milliseconds(first),
                "committed_ms": milliseconds(committedAt)]
    }
}
