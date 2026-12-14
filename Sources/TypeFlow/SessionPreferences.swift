import Foundation

/// Transient local hints, keyed only by coarse application category and short words.
struct SessionPreferences {
    private struct Key: Hashable {
        let category: String
        let value: String
    }
    private struct Choice {
        let word: String
        let code: String
        let streak: Int
    }
    private var words: [Key: Choice] = [:]
    private var pairs: [Key: Choice] = [:]

    private static func compact(_ code: String) -> String {
        code.filter { $0 != " " && $0 != "'" }
    }

    private static func han(_ text: String) -> Bool {
        (1...6).contains(text.count) && text.unicodeScalars.allSatisfy { (0x4e00...0x9fff).contains($0.value) }
    }

    mutating func record(category: String, code raw: String, word: String, previous: String) {
        let code = Self.compact(raw)
        guard Self.han(word), (2...32).contains(code.utf8.count),
              code.utf8.allSatisfy({ (97...122).contains($0) }) else { return }
        func remember(_ table: inout [Key: Choice], value: String) {
            let key = Key(category: category, value: value)
            if table.count >= 512 && table[key] == nil { table.removeAll() }
            let last = table[key]
            let repeats = last?.word == word && last?.code == code ? (last?.streak ?? 0) : 0
            table[key] = Choice(word: word, code: code, streak: min(4, repeats + 1))
        }
        remember(&words, value: code)
        if Self.han(previous) { remember(&pairs, value: previous) }
    }

    func boost(category: String, code: String, word: String) -> Double {
        guard let choice = words[Key(category: category, value: Self.compact(code))],
              choice.word == word, choice.streak >= 2 else { return 0 }
        return Double(choice.streak) * 0.6
    }

    func complete(category: String, previous: String, prefix raw: String) -> (word: String, code: String)? {
        let prefix = Self.compact(raw)
        guard prefix.count >= 2, let choice = pairs[Key(category: category, value: previous)],
              choice.streak >= 2, choice.code.count > prefix.count, choice.code.hasPrefix(prefix) else { return nil }
        return (choice.word, choice.code)
    }

    func nextWord(category: String, previous: String) -> String? {
        guard let choice = pairs[Key(category: category, value: previous)],
              choice.streak >= 2 else { return nil }
        return choice.word
    }
}
