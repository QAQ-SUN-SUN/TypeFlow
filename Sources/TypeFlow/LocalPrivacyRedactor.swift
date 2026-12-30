#if os(macOS)
import Carbon
#endif
import Foundation

/// End-to-end local privacy redaction gate for macOS.
/// Runs strictly on-device before any typing telemetry or learning event is queued or transmitted.
public enum LocalPrivacyRedactor {
    private static let sensitiveAppBundleIDs: Set<String> = [
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane"
    ]

    private static let apiKeyPatterns: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: "\\bsk-[A-Za-z0-9_\\-]{16,}\\b"),
        try! NSRegularExpression(pattern: "\\bAQ\\.[A-Za-z0-9_\\-]{16,}\\b"),
        try! NSRegularExpression(pattern: "\\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\\b"),
        try! NSRegularExpression(pattern: "\\bAIza[0-9A-Za-z_\\-]{20,}\\b"),
        try! NSRegularExpression(pattern: "\\bAKIA[0-9A-Z]{16}\\b"),
        try! NSRegularExpression(pattern: "\\btf_[0-9a-fA-F]{16,}\\b"),
        try! NSRegularExpression(pattern: "\\bxox[baprs]-[0-9A-Za-z\\-]{16,}\\b"),
        try! NSRegularExpression(pattern: "\\beyJ[A-Za-z0-9_\\-]{10,}\\.[A-Za-z0-9_\\-]{10,}\\.[A-Za-z0-9_\\-]{10,}\\b"),
        try! NSRegularExpression(pattern: "Bearer\\s+[A-Za-z0-9_\\-\\.=]{16,}", options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: "-----BEGIN\\s+[A-Z ]*PRIVATE KEY-----")
    ]

    private static let cardRegex = try! NSRegularExpression(pattern: "(?<!\\d)(?:\\d[ \\-]?){16,19}(?!\\d)")
    private static let cnIDRegex = try! NSRegularExpression(
        pattern: "(?<!\\d)[1-9]\\d{5}(?:19|20)\\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\\d|3[01])\\d{3}[\\dXx](?!\\d)"
    )
    private static let cnPhoneRegex = try! NSRegularExpression(pattern: "(?<!\\d)1[3-9]\\d{9}(?!\\d)")
    private static let emailRegex = try! NSRegularExpression(pattern: "\\b[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}\\b")
    private static let pureOTPRegex = try! NSRegularExpression(pattern: "^\\d{4,8}$")
    private static let otpContextRegex = try! NSRegularExpression(
        pattern: "(?:验证码|校验码|动态码|安全码|口令|otp|verify|verification|code)",
        options: [.caseInsensitive]
    )
    private static let otpTokenRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9]{4,8}$")
    private static let passwordContextRegex = try! NSRegularExpression(
        pattern: "(?:密码|口令|passcode|password|passwd|pwd|secret|token|apikey|api_key)",
        options: [.caseInsensitive]
    )
    private static let cnAddrRegionRegex = try! NSRegularExpression(
        pattern: "(?:省|市|区|县|镇|乡|街道|路|街|巷|弄|胡同|大道|小区|花园|公寓|大厦|广场|苑|村|里)"
    )
    private static let cnAddrUnitRegex = try! NSRegularExpression(
        pattern: "(?:\\d+|[一二三四五六七八九十百]+)\\s*(?:号楼|号院|号|栋|幢|座|单元|室|楼|层)"
    )
    private static let tokenCandidateRegex = try! NSRegularExpression(
        pattern: "[A-Za-z0-9!@#$%^&*()_+\\-=\\[\\]{};:,.<>?/~`|\\\\]{12,}"
    )

    public static func isSecureInputActive() -> Bool {
#if os(macOS)
        return IsSecureEventInputEnabled()
#else
        return false // UIKit substitutes the system keyboard in secure text fields.
#endif
    }

    enum InputPolicy {
        case blocked, localOnly, standard
    }

    // System Settings has ordinary search fields. Secure input always takes precedence.
    static func inputPolicy(bundleID: String?, secureInput: Bool = isSecureInputActive()) -> InputPolicy {
        guard !secureInput else { return .blocked }
        let id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if id == "com.apple.systempreferences" { return .localOnly }
        if sensitiveAppBundleIDs.contains(where: { $0.lowercased() == id })
            || id.contains("1password") || id.contains("bitwarden") || id.contains("keepass") {
            return .blocked
        }
        return .standard
    }

    public static func isSensitiveApp(bundleID: String?) -> Bool {
        inputPolicy(bundleID: bundleID, secureInput: false) != .standard
    }

    public static func isSensitive(text: String, contextHint: String = "") -> Bool {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return false }
        let ctx = contextHint.trimmingCharacters(in: .whitespacesAndNewlines)

        let fullRange = NSRange(location: 0, length: (s as NSString).length)
        for regex in apiKeyPatterns {
            if regex.firstMatch(in: s, options: [], range: fullRange) != nil {
                return true
            }
        }

        // Chinese 18-digit ID card
        for match in cnIDRegex.matches(in: s, options: [], range: fullRange) {
            let candidate = (s as NSString).substring(with: match.range)
            if isValidChineseID(candidate) {
                return true
            }
        }

        // Bank card (16-19 digits, Luhn valid or common BIN)
        for match in cardRegex.matches(in: s, options: [], range: fullRange) {
            let raw = (s as NSString).substring(with: match.range)
            let digits = raw.filter { $0.isNumber }
            if digits.count >= 16 && digits.count <= 19 {
                if isValidLuhn(digits)
                    || digits.hasPrefix("4")
                    || digits.hasPrefix("5")
                    || digits.hasPrefix("62")
                    || digits.hasPrefix("34")
                    || digits.hasPrefix("37") {
                    return true
                }
            }
        }

        if cnPhoneRegex.firstMatch(in: s, options: [], range: fullRange) != nil { return true }
        if emailRegex.firstMatch(in: s, options: [], range: fullRange) != nil { return true }
        if s.range(of: #"(?:验证码|校验码|动态码|OTP|verification code)\s*[:：]?\s*[A-Za-z0-9]{4,8}"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        if pureOTPRegex.firstMatch(in: s, options: [], range: fullRange) != nil { return true }

        if s.range(of: #"(?:密码|口令|password|passwd|pwd|secret|token|api[_ ]?key)\s*(?:[:=：]|是)\s*\S+"#,
                   options: [.regularExpression, .caseInsensitive]) != nil { return true }

        if !ctx.isEmpty && ctx != s {
            let ctxRange = NSRange(location: 0, length: (ctx as NSString).length)
            if otpContextRegex.firstMatch(in: ctx, options: [], range: ctxRange) != nil,
               otpTokenRegex.firstMatch(in: s, options: [], range: fullRange) != nil,
               s.contains(where: { $0.isNumber }) {
                return true
            }
            if passwordContextRegex.firstMatch(in: ctx, options: [], range: ctxRange) != nil,
               s.count >= 4 {
                return true
            }
        }

        for match in tokenCandidateRegex.matches(in: s, options: [], range: fullRange) {
            let tok = (s as NSString).substring(with: match.range)
            if isHighEntropySecret(tok) {
                return true
            }
        }

        if cnAddrRegionRegex.firstMatch(in: s, options: [], range: fullRange) != nil,
           cnAddrUnitRegex.firstMatch(in: s, options: [], range: fullRange) != nil {
            return true
        }
        if !ctx.isEmpty {
            let combined = ctx + s
            let combRange = NSRange(location: 0, length: (combined as NSString).length)
            if cnAddrRegionRegex.firstMatch(in: combined, options: [], range: combRange) != nil,
               cnAddrUnitRegex.firstMatch(in: combined, options: [], range: combRange) != nil {
                return true
            }
        }

        return false
    }

    public static func shouldDropEvent(fields: [String], contextHint: String = "", bundleID: String? = nil) -> Bool {
        if inputPolicy(bundleID: bundleID) != .standard {
            return true
        }
        for f in fields where !f.isEmpty {
            if isSensitive(text: f, contextHint: contextHint) {
                return true
            }
        }
        return false
    }

    private static func isValidLuhn(_ digits: String) -> Bool {
        var sum = 0
        for (idx, ch) in digits.reversed().enumerated() {
            guard let n = ch.wholeNumberValue else { return false }
            if idx % 2 == 1 {
                let d = n * 2
                sum += d > 9 ? d - 9 : d
            } else {
                sum += n
            }
        }
        return sum % 10 == 0
    }

    private static func isValidChineseID(_ id: String) -> Bool {
        let chars = Array(id)
        guard chars.count == 18 else { return false }
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkMap = Array("10X98765432")
        var total = 0
        for i in 0..<17 {
            guard let d = chars[i].wholeNumberValue else { return false }
            total += d * weights[i]
        }
        return checkMap[total % 11] == Character(String(chars[17]).uppercased())
    }

    private static func isHighEntropySecret(_ token: String) -> Bool {
        guard token.count >= 12 else { return false }
        if token.hasPrefix("http://") || token.hasPrefix("https://") || token.hasPrefix("/") {
            return false
        }
        var classes = 0
        if token.contains(where: { $0 >= "a" && $0 <= "z" }) { classes += 1 }
        if token.contains(where: { $0 >= "A" && $0 <= "Z" }) { classes += 1 }
        if token.contains(where: { $0 >= "0" && $0 <= "9" }) { classes += 1 }
        if token.contains(where: { !$0.isLetter && !$0.isNumber }) { classes += 1 }
        guard classes >= 3 else { return false }

        var freq: [Character: Int] = [:]
        for ch in token { freq[ch, default: 0] += 1 }
        let n = Double(token.count)
        let entropy = freq.values.reduce(0.0) { acc, c in
            let p = Double(c) / n
            return acc - p * log2(p)
        }
        return entropy >= 3.5
    }
}
