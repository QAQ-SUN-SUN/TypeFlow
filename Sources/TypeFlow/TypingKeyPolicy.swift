import AppKit

struct CapitalizedWordState {
    enum Action: Equatable {
        case rime
        case passThrough
        case start(rawPrefix: String?)
    }

    private var length = 0

    mutating func reset() {
        length = 0
    }

    mutating func handle(
        _ characters: String?,
        backspace: Bool,
        hasShortcutModifier: Bool,
        isComposing: Bool,
        rawInput: @autoclosure () -> String?
    ) -> Action {
        let byte = characters.flatMap { $0.utf8.count == 1 ? $0.utf8.first : nil }
        if length > 0 {
            if hasShortcutModifier {
                reset()
            } else if backspace {
                length -= 1
            } else if let byte, Self.isWordByte(byte) {
                length += 1
            } else {
                reset()
            }
            return .passThrough
        }

        guard !hasShortcutModifier, let byte, (65...90).contains(byte) else { return .rime }
        let prefix = isComposing ? rawInput() : nil
        if isComposing && (prefix?.utf8.allSatisfy(Self.isWordByte) != true) { return .rime }
        length = (prefix?.utf8.count ?? 0) + 1
        return .start(rawPrefix: prefix)
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
    }
}

enum TypingKeyPolicy {
    enum CandidateShortcut: Equatable {
        case character(CandidateCharacterEdge)
        case delete
    }

    static func candidateShortcut(_ characters: String?, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> CandidateShortcut? {
        if flags.isEmpty {
            if characters == "[" { return .character(.first) }
            if characters == "]" { return .character(.last) }
        }
        if (flags == [.shift] && keyCode == 51) || (flags == [.control] && [51, 117].contains(keyCode)) {
            return .delete
        }
        return nil
    }

    static func commitsRawOnReturn(isChinese: Bool, isComposing: Bool, flags: NSEvent.ModifierFlags) -> Bool {
        isChinese && isComposing && flags.isEmpty
    }

    static func rawASCII(input: String?, preedit: String) -> String? {
        // Older librime builds can omit get_input. Their preedit can add syllable spaces.
        let raw = input ?? preedit.replacingOccurrences(of: " ", with: "")
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return raw
    }

    static func programmerPunctuation(_ characters: String?, enabled: Bool, hasShortcutModifier: Bool) -> String? {
        guard enabled, !hasShortcutModifier, let characters, characters.utf8.count == 1,
              "`~/\\|<>[]{}".contains(characters) else { return nil }
        return characters
    }
}

// While Rime is redeploying, IMK lets the host insert letters normally. Only reclaim
// a short contiguous prefix on the next letter, after checking the actual host text.
struct PassthroughPrefix {
    let range: NSRange
    let text: String
    let time: TimeInterval

    static func letter(_ characters: String?, flags: NSEvent.ModifierFlags) -> String? {
        guard flags.intersection([.command, .control, .option, .shift, .capsLock]).isEmpty,
              let characters, characters.utf8.count == 1, let byte = characters.utf8.first,
              (97...122).contains(byte) else { return nil }
        return characters
    }

    init?(previous: Self?, letter: String, selection: NSRange, time: TimeInterval) {
        guard selection.location != NSNotFound, selection.length == 0 else { return nil }
        if let previous, previous.continues(at: selection, time: time) {
            text = previous.text + letter
        } else {
            text = letter
        }
        range = NSRange(location: selection.location + 1 - text.utf8.count, length: text.utf8.count)
        self.time = time
    }

    func continues(at selection: NSRange, time: TimeInterval) -> Bool {
        selection == NSRange(location: NSMaxRange(range), length: 0) && time - self.time <= 1 && range.length < 32
    }
}
