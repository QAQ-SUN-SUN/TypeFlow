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
