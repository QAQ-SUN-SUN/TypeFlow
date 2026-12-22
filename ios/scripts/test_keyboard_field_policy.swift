// swiftc ios/TypeFlowKeyboard/KeyboardFieldPolicy.swift ios/scripts/test_keyboard_field_policy.swift -o /tmp/test_keyboard_field_policy && /tmp/test_keyboard_field_policy
import Foundation

@main
struct KeyboardFieldPolicyTests {
    static func main() {
        let first = UUID(), second = UUID()
        var state = KeyboardFieldPolicy()
        let ordinary = KeyboardFieldPolicy.Kind(protected: false, oneTimeCode: false, textKeyboard: true)
        let textCode = KeyboardFieldPolicy.Kind(protected: false, oneTimeCode: true, textKeyboard: true)
        precondition(state.update(document: first, kind: ordinary))
        precondition(state.isChinese && !state.isPrivate && state.spaceTitle == nil)

        // A stale classification may be corrected on appearance or at the first key.
        precondition(state.update(document: first, kind: textCode))
        precondition(state.isPrivate && !state.isChinese && state.spaceTitle == "直输")
        precondition(state.update(document: first, kind: ordinary))
        precondition(state.isChinese && !state.isPrivate)

        for _ in 0..<2 {
            let preference = state.isChinese
            precondition(state.update(document: first, kind: textCode))
            precondition(!state.isChinese && state.isPrivate)
            state.toggleLanguage()
            precondition(!state.update(document: first, kind: textCode))
            precondition(state.isPrivate && state.isChinese && state.spaceTitle == "本地拼音")
            precondition(state.update(document: second, kind: textCode))
            precondition(!state.isChinese)
            state.toggleLanguage()
            state.endSession()
            precondition(state.update(document: second, kind: textCode))
            precondition(!state.isChinese)
            precondition(state.update(document: first, kind: ordinary))
            precondition(state.isChinese == preference)
            state.toggleLanguage()
        }

        for protected in [true, false] {
            for otp in [true, false] {
                for text in [true, false] where protected || (otp && !text) {
                    _ = state.update(document: first, kind: textCode)
                    state.toggleLanguage()
                    precondition(state.update(document: first, kind: .init(
                        protected: protected, oneTimeCode: otp, textKeyboard: text)))
                    state.toggleLanguage()
                    precondition(state.isPrivate && !state.isChinese && state.spaceTitle == "仅直输")
                }
            }
        }
        print("Keyboard field policy tests passed")
    }
}
