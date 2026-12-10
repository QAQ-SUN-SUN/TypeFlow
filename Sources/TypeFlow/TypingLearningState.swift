import Foundation

enum CandidateCharacterEdge: String {
    case first
    case last

    func character(in text: String) -> Character? {
        self == .first ? text.first : text.last
    }
}

struct NumericPunctuationState {
    private(set) var followsDigit = false

    mutating func observe(_ text: String?) {
        followsDigit = text?.last.map { "0123456789".contains($0) } ?? false
    }

    func halfWidth(_ key: String?, preedit: String?) -> String? {
        guard let key, [".", ":", ","].contains(key) else { return nil }
        if let preedit, !preedit.isEmpty {
            return preedit.last.map { "0123456789".contains($0) } == true ? key : nil
        }
        return followsDigit ? key : nil
    }
}

struct RetypeDraft: Equatable {
    let text: String
    let code: String

    init?(text: String, code: String) {
        let code = code.lowercased().trimmingCharacters(in: .whitespaces)
        guard (4...80).contains(text.count), (4...560).contains(code.count),
              text.unicodeScalars.allSatisfy({ (0x3400...0x9fff).contains($0.value) }),
              code.utf8.allSatisfy({ (97...122).contains($0) || $0 == 32 || $0 == 39 }) else { return nil }
        self.text = text
        self.code = code
    }
}

struct RetypeDraftBuffer {
    static let window: TimeInterval = 15
    private static let capacity = 6
    private var slots: [(RetypeDraft, TimeInterval)?] = Array(repeating: nil, count: capacity)
    private var next = 0

    mutating func append(_ draft: RetypeDraft, at time: TimeInterval) {
        slots[next] = (draft, time)
        next = (next + 1) % Self.capacity
    }

    func recent(at time: TimeInterval) -> [RetypeDraft] {
        (0..<Self.capacity).compactMap { offset in
            guard let (draft, timestamp) = slots[(next + offset) % Self.capacity],
                  time >= timestamp, time - timestamp <= Self.window else { return nil }
            return draft
        }
    }
}
