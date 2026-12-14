import Foundation

enum OfflineTools {
    static func calendar(_ code: String, now: Date = Date()) -> String? {
        let format: String
        switch code {
        case "rq": format = "yyyy-MM-dd"
        case "sj": format = "HH:mm"
        case "xq": format = "EEEE"
        default: return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = format
        return formatter.string(from: now)
    }

    static func calculate(_ expression: String) -> String? {
        let chars = Array(expression)
        var i = 0
        func number() -> Double? {
            let start = i
            if i < chars.count && chars[i] == "-" { i += 1 }
            while i < chars.count && (chars[i].isNumber || chars[i] == ".") { i += 1 }
            return Double(String(chars[start..<i]))
        }
        func product() -> Double? {
            guard var result = number() else { return nil }
            while i < chars.count && (chars[i] == "*" || chars[i] == "/") {
                let op = chars[i]
                i += 1
                guard let operand = number() else { return nil }
                result = op == "*" ? result * operand : result / operand
            }
            return result
        }
        guard var result = product() else { return nil }
        while i < chars.count {
            let op = chars[i]
            i += 1
            guard op == "+" || op == "-", let operand = product() else { return nil }
            result += op == "+" ? operand : -operand
        }
        guard result.isFinite else { return nil }
        return String(format: "%.12g", locale: Locale(identifier: "en_US_POSIX"), result)
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (0x4E00...0x9FFF).contains(scalar.value)
    }

    private static func isASCIIAlphaNum(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
    }

    private static func needsSpaceBetween(_ left: Character, _ right: Character) -> Bool {
        (isCJK(left) && isASCIIAlphaNum(right)) || (isASCIIAlphaNum(left) && isCJK(right))
    }

    static func applyCJKSpacing(_ text: String, precedingCharacter: Character? = nil) -> String {
        guard !text.isEmpty else { return text }
        if text.contains("://") || text.contains("@") || text.contains("/") || text.contains("\\") {
            return text
        }
        var result = ""
        result.reserveCapacity(text.count + 4)
        var previous = precedingCharacter
        for ch in text {
            if let prev = previous, needsSpaceBetween(prev, ch) {
                result.append(" ")
            }
            result.append(ch)
            previous = ch
        }
        return result
    }

    static func autoPairPunctuation(for key: String) -> String? {
        switch key {
        case "(": return "（）"
        case "[": return "【】"
        case "\"": return "“”"
        case "'": return "‘’"
        case "<": return "《》"
        default: return nil
        }
    }
}
