import Foundation

/// A text keyboard can carry an OTP hint even in a chat editor. Only an explicit
/// language switch in that document enables dictionary-only composition.
struct KeyboardFieldPolicy {
    enum Kind {
        case ordinary, directOnly, textCode

        init(protected: Bool, oneTimeCode: Bool, textKeyboard: Bool) {
            if protected { self = .directOnly }
            else if oneTimeCode { self = textKeyboard ? .textCode : .directOnly }
            else { self = .ordinary }
        }
    }

    private var document: UUID?
    private var kind: Kind = .ordinary
    private var ordinaryChinese = true
    private var localChinese = false

    var isPrivate: Bool { kind != .ordinary }
    var isChinese: Bool { isPrivate ? localChinese : ordinaryChinese }
    var spaceTitle: String? {
        switch kind {
        case .ordinary: return nil
        case .directOnly: return "仅直输"
        case .textCode: return localChinese ? "本地拼音" : "直输"
        }
    }

    /// A change invalidates composition and pending results, even if the host
    /// reused its document identifier while updating the field traits.
    mutating func update(document: UUID, kind: Kind) -> Bool {
        guard self.document != document || self.kind != kind else { return false }
        self.document = document
        self.kind = kind
        localChinese = false
        return true
    }

    mutating func endSession() {
        document = nil
        localChinese = false
    }

    mutating func disableChinese() {
        ordinaryChinese = false
        localChinese = false
    }

    mutating func toggleLanguage() {
        switch kind {
        case .ordinary: ordinaryChinese.toggle()
        case .directOnly: break
        case .textCode: localChinese.toggle()
        }
    }
}
