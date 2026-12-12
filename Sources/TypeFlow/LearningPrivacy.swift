import CryptoKit
import Foundation

extension TypeFlowConfig {
    var learningScope: String {
        let base = hostServerURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\r\n"))
        let token = hostAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return SHA256.hash(data: Data((base + "\0" + token).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func sameLearningSettings(as other: Self) -> Bool {
        enableLocalLearning == other.enableLocalLearning && enableLearningUpload == other.enableLearningUpload
            && enableAIFeedback == other.enableAIFeedback && enableAutoLexiconSync == other.enableAutoLexiconSync
            && excludedLearningApps == other.excludedLearningApps && excludedLearningTerms == other.excludedLearningTerms
    }

    func permitsLearning(_ fields: [String], context: String = "", bundleID: String?) -> Bool {
        func items(_ raw: String) -> [String] {
            raw.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        }
        let id = bundleID?.lowercased() ?? ""
        let apps = items(excludedLearningApps)
        guard apps.isEmpty || (!id.isEmpty && !apps.contains(where: { $0.hasSuffix(".") ? id.hasPrefix($0) : id == $0 })) else {
            return false
        }
        let terms = items(excludedLearningTerms)
        let all = fields + [context]
        return !all.contains { value in terms.contains { value.lowercased().contains($0) } }
            && !LocalPrivacyRedactor.shouldDropEvent(fields: all, contextHint: context, bundleID: bundleID)
    }
}

enum ShortLearning {
    static func rank(page: Int, pageSize: Int, displayIndex: Int) -> Int {
        max(0, page) * max(1, pageSize) + max(0, displayIndex) + 1
    }

    static func word(_ text: String, limit: Int = 8) -> Bool {
        (1...limit).contains(text.unicodeScalars.count)
            && text.unicodeScalars.allSatisfy { (0x4e00...0x9fff).contains($0.value) }
    }

    static func code(_ raw: String) -> String? {
        guard raw.utf8.count <= 48 else { return nil }
        let compact = raw.lowercased().filter { $0 != " " && $0 != "'" }
        guard (1...32).contains(compact.utf8.count), compact.utf8.allSatisfy({ (97...122).contains($0) }) else {
            return nil
        }
        return compact
    }

    // Mirror the host's high-confidence QWERTY mistakes. A rewrite is not a typo.
    static func typo(_ wrong: String, _ right: String) -> Bool {
        guard wrong != right, wrong.count >= 3, right.count >= 3,
              code(wrong) == wrong, code(right) == right, abs(wrong.count - right.count) <= 1 else { return false }
        func neighbors(_ a: Character, _ b: Character) -> Bool {
            func point(_ key: Character) -> (Double, Double) {
                for (y, row) in ["qwertyuiop", "asdfghjkl", "zxcvbnm"].enumerated() {
                    if let x = Array(row).firstIndex(of: key) {
                        return (Double(x) + [0, 0.25, 0.75][y], Double(y))
                    }
                }
                return (.infinity, .infinity)
            }
            let p = point(a), q = point(b)
            return hypot(p.0 - q.0, p.1 - q.1) <= 1.35
        }
        let a = Array(wrong), b = Array(right)
        if a.count == b.count {
            let changes = a.indices.filter { a[$0] != b[$0] }
            let i = changes[0]
            if changes.count == 1 { return neighbors(a[i], b[i]) }
            return changes.count == 2 && changes[1] == i + 1 && a[i] == b[i + 1] && a[i + 1] == b[i]
        }
        let longer = a.count > b.count ? a : b
        let shorter = a.count > b.count ? b : a
        return longer.indices.contains { i in
            var candidate = longer
            let key = candidate.remove(at: i)
            return candidate == shorter && (a.count < b.count || (i > 0 && neighbors(key, longer[i - 1]))
                || (i + 1 < longer.count && neighbors(key, longer[i + 1])))
        }
    }
}

struct RetypeCorrection: Equatable {
    let wrong: String
    let right: String
    let text: String

    // Require aligned syllables and unchanged surrounding text. Never serialize a draft.
    static func extract(from draft: RetypeDraft, final: RetypeDraft) -> Self? {
        let old = draft.code.split { $0 == " " || $0 == "'" }
        let new = final.code.split { $0 == " " || $0 == "'" }
        guard old.count == draft.text.count, new.count == final.text.count, old.count == new.count else { return nil }
        let before = Array(draft.text), after = Array(final.text)
        let changed = old.indices.filter { old[$0] != new[$0] || before[$0] != after[$0] }
        guard let start = changed.first, let end = changed.last, end - start < 4,
              old.count - (end - start + 1) >= 2 else { return nil }
        let span = start...end
        let wrong = old[span].joined(), right = new[span].joined()
        let text = String(after[span])
        guard ShortLearning.word(text), ShortLearning.code(right) != nil,
              wrong == right || ShortLearning.typo(wrong, right) else { return nil }
        return Self(wrong: wrong, right: right, text: text)
    }
}
