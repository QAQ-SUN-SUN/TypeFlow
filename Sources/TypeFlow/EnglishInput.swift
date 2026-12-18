import Foundation

struct EnglishLexicon {
    // Build the index off the keyboard event path, including the initial disk read.
    static let bundled = Task.detached(priority: .utility) {
        let dir = RimeEngine.shared.sharedDataDir.appendingPathComponent("en_dicts")
        return EnglishLexicon(files: ["en.dict.yaml", "en_ext.dict.yaml"].compactMap {
            try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)
        })
    }

    private var groups: [String: [String]] = [:]

    init(files: [String]) {
        // Keep common completions available in development builds without rime-ice.
        var words = "hello help here world work where what when welcome thanks thank there this that these their time today tomorrow how have good great morning evening you your yes please people about because would should could Apple Swift GitHub iPhone TypeFlow".split(separator: " ").map(String.init)
        for file in files {
            var inBody = false
            for line in file.split(whereSeparator: \.isNewline) {
                if line == "..." { inBody = true; continue }
                guard inBody, let tab = line.firstIndex(of: "\t") else { continue }
                let word = line[..<tab]
                guard (3...48).contains(word.utf8.count), word.allSatisfy({ $0.isASCII && $0.isLetter }) else { continue }
                words.append(String(word))
            }
        }
        var seen = Set<String>()
        for word in words where seen.insert(word.lowercased()).inserted {
            groups[word.prefix(2).lowercased(), default: []].append(word)
        }
    }

    func candidates(_ prefix: String) -> [String] {
        let key = prefix.lowercased()
        let upper = prefix == prefix.uppercased()
        var result: [String] = []
        for word in groups[String(key.prefix(2))] ?? [] where word.utf8.count > prefix.utf8.count && word.lowercased().hasPrefix(key) {
            if upper {
                result.append(word.uppercased())
            } else if word == word.lowercased() {
                result.append(prefix + word.dropFirst(prefix.count))
            } else {
                result.append(word)
            }
            if result.count == 5 { break }
        }
        return result
    }
}

struct EnglishInput {
    let output: String
    let prefix: String

    init(before: String, atDocumentStart: Bool, letter: String, capitalize: Bool, separate: Bool) {
        let previous = before.reversed().first { !$0.isWhitespace || $0.isNewline }
        let start = previous.map { $0.isNewline || "。！？".contains($0)
            || (".!?".contains($0) && before.last?.isWhitespace == true) } ?? atDocumentStart
        let typed = capitalize && start ? letter.uppercased() : letter
        output = separate ? " " + typed : typed
        let context = separate ? "" : before
        let stem = context.reversed().prefix { $0.isASCII && $0.isLetter }
        let boundary = context.dropLast(stem.count).last
        let valid = boundary.map { $0.isWhitespace || "([{\"“‘".contains($0) } ?? (atDocumentStart || separate)
        prefix = valid ? String(stem.reversed()) + typed : ""
    }
}
