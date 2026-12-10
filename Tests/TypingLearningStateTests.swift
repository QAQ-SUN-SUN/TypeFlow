import Foundation

struct TypingLearningStateTests {
    func testCapitalizedWordPassesThroughUntilBoundary() {
        for boundary in [" ", ".", ",", "[", "\r", "\t"] {
            var state = CapitalizedWordState()
            expectEqual(state.handle("M", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
            for letter in "acBook2" {
                expectEqual(state.handle(String(letter), backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
            }
            expectEqual(state.handle(boundary, backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
            expectEqual(state.handle("w", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        }
    }

    func testCamelCaseUsesRawPrefixAndPreservesShortcuts() {
        var state = CapitalizedWordState()
        expectEqual(state.handle("o", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        expectEqual(state.handle("H", backspace: false, hasShortcutModifier: false, isComposing: true, rawInput: "git"), .start(rawPrefix: "git"))
        expectEqual(state.handle("u", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
        expectEqual(state.handle("V", backspace: false, hasShortcutModifier: true, isComposing: false, rawInput: nil), .passThrough)
        expectEqual(state.handle("w", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        expectEqual(state.handle("A", backspace: false, hasShortcutModifier: true, isComposing: false, rawInput: nil), .rime)
        expectEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: true, rawInput: "ni'hao"), .rime)
    }

    func testBackspaceAndModeSwitchEndCapitalizedWord() {
        var state = CapitalizedWordState()
        expectEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
        expectEqual(state.handle(nil, backspace: true, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
        expectEqual(state.handle("n", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        expectEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
        state.reset()
        expectEqual(state.handle("n", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
    }

    func testRawReturnUsesCompositionAndOriginalASCII() {
        expect(TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: true, flags: []))
        expect(!TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: false, flags: []))
        expect(!TypingKeyPolicy.commitsRawOnReturn(isChinese: false, isComposing: true, flags: []))
        expect(!TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: true, flags: [.option]))
        expectEqual(TypingKeyPolicy.rawASCII(input: "localhost", preedit: "lo cal host"), "localhost")
        expectEqual(TypingKeyPolicy.rawASCII(input: "ni'hao", preedit: "你好"), "ni'hao")
        expectEqual(TypingKeyPolicy.rawASCII(input: nil, preedit: "ni hao"), "nihao")
        expectNil(TypingKeyPolicy.rawASCII(input: nil, preedit: "你好"))
    }

    func testProgrammerPunctuationAndCandidateShortcuts() {
        for key in "`~/\\|<>[]{}" {
            expectEqual(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: false), String(key))
            expectNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: false, hasShortcutModifier: false))
            expectNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: true))
        }
        for key in ",.?!:、" {
            expectNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: false))
        }
        expectEqual(TypingKeyPolicy.candidateShortcut("[", keyCode: 33, flags: []), .character(.first))
        expectEqual(TypingKeyPolicy.candidateShortcut("]", keyCode: 30, flags: []), .character(.last))
        expectEqual(TypingKeyPolicy.candidateShortcut(nil, keyCode: 51, flags: [.shift]), .delete)
        expectEqual(TypingKeyPolicy.candidateShortcut(nil, keyCode: 117, flags: [.control]), .delete)
        expectNil(TypingKeyPolicy.candidateShortcut("{", keyCode: 33, flags: [.shift]))
        expectNil(TypingKeyPolicy.candidateShortcut("[", keyCode: 33, flags: [.command]))
    }

    func testTypingOptionsDefaultOffAndRoundTrip() throws {
        var config = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        expect(!config.enableProgrammerPunctuation)
        expect(!config.enableShiftSpaceFullShape)
        config.enableProgrammerPunctuation = true
        config.enableShiftSpaceFullShape = true
        let saved = try JSONEncoder().encode(config)
        expectEqual(try JSONDecoder().decode(TypeFlowConfig.self, from: saved), config)
    }

    func testCharacterEdgesPreserveGraphemeClusters() {
        expectEqual(CandidateCharacterEdge.first.character(in: "𠮷野"), "𠮷")
        expectEqual(CandidateCharacterEdge.last.character(in: "家👩🏽‍💻"), "👩🏽‍💻")
        expectEqual(CandidateCharacterEdge.first.character(in: "字"), "字")
        expectEqual(CandidateCharacterEdge.last.character(in: "字"), "字")
        expectNil(CandidateCharacterEdge.first.character(in: ""))
    }

    func testHalfWidthAfterASCIIDigitsAndReset() {
        var state = NumericPunctuationState()
        var normalized = ""
        for key in "192.168.1.1" {
            let text = state.halfWidth(String(key), preedit: nil) ?? String(key)
            normalized += text
            if key == "." {
                expectPresent(state.halfWidth(".", preedit: nil))
            }
            state.observe(text)
        }
        expectEqual(normalized, "192.168.1.1")
        expectEqual(state.halfWidth(":", preedit: nil), ":")
        expectEqual(state.halfWidth(",", preedit: nil), ",")
        expectNil(state.halfWidth(".", preedit: "拼音"))
        state.observe("３")
        expectNil(state.halfWidth(".", preedit: nil))
        expectEqual(state.halfWidth(",", preedit: "12"), ",")
        state.observe(nil)
        expectNil(state.halfWidth(".", preedit: nil))
        state.observe("地址")
        expectNil(state.halfWidth(":", preedit: nil))
    }

    func testTombstonePreservesOriginalIndicesAndRejectsOldBoosts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appendingPathComponent("learning.json")
        let reranker = LocalCandidateReranker(cacheURL: cache)
        let candidates = [
            RimeCandidateItem(id: 0, text: "误词", comment: ""),
            RimeCandidateItem(id: 1, text: "正确", comment: ""),
            RimeCandidateItem(id: 2, text: "示例", comment: "")
        ]
        reranker.applySyncedBundle(
            version: 1, unigramBoost: ["wuci": [["正确", 10.0]]], contextBigrams: [:]
        )
        let beforeDelete = reranker.rerank(candidates: candidates, code: "wu ci", prevText: "")
        expectEqual(beforeDelete.indexMap, [1, 0, 2])

        reranker.blockLocalTerm("误词")
        reranker.recordLocalCommit(code: "wuci", text: "误词", rank: 2, prevText: "前文")
        let pending = reranker.pendingTermDeletions()
        expectEqual(Set(pending.keys), ["误词"])

        let reloaded = LocalCandidateReranker(cacheURL: cache)
        expectEqual(reloaded.pendingTermDeletions(), pending)
        reloaded.applySyncedBundle(
            version: 2,
            unigramBoost: ["wuci": [["误词", 30.0], ["正确", 10.0]]],
            contextBigrams: ["前文": [["误词", 30.0]]],
            tombstones: ["shili\t示例": Int(Date().timeIntervalSince1970)]
        )
        expectEqual(reloaded.rerank(candidates: candidates, code: "wuci", prevText: "前文").indexMap, [1, 2])
        expectEqual(reloaded.rerank(candidates: candidates, code: "shi'li", prevText: "").indexMap, [1])
        expect(reloaded.rerank(candidates: [candidates[0]], code: "wuci", prevText: "").items.isEmpty)
        reloaded.acknowledgeDeletions(pending)
        expect(reloaded.pendingTermDeletions().isEmpty)
        expect(reloaded.isBlocked(code: "wuci", text: "误词"))
    }

    func testRetypeDraftsAreBoundedAndExpireWithinFifteenSeconds() {
        let first = unwrap(RetypeDraft(text: "打开主机", code: "da kai zhu ji"))
        let second = unwrap(RetypeDraft(text: "关闭主机", code: "guan bi zhu ji"))
        var buffer = RetypeDraftBuffer()
        buffer.append(first, at: 1)
        buffer.append(second, at: 2)
        expectEqual(buffer.recent(at: 16), [first, second])
        expectEqual(buffer.recent(at: 16.1), [second])
        expect(buffer.recent(at: 17.1).isEmpty)

        buffer.append(first, at: 20)
        for offset in 1...6 {
            buffer.append(second, at: 20 + Double(offset))
        }
        expectEqual(buffer.recent(at: 26), Array(repeating: second, count: 6))
        expectNil(RetypeDraft(text: "混入123456", code: "hun ru"))
        expectNil(RetypeDraft(text: "打开主机", code: "sk-example123"))
    }
}

// Compile this runner with the production state, reranker, and Rime engine sources.
/// Command Line Tools can run it without Xcode or the XCTest framework.
@main
enum TypingLearningStateTestRunner {
    static func main() throws {
        let tests = TypingLearningStateTests()
        tests.testCharacterEdgesPreserveGraphemeClusters()
        tests.testHalfWidthAfterASCIIDigitsAndReset()
        try tests.testTombstonePreservesOriginalIndicesAndRejectsOldBoosts()
        tests.testRetypeDraftsAreBoundedAndExpireWithinFifteenSeconds()
        tests.testCapitalizedWordPassesThroughUntilBoundary()
        tests.testCamelCaseUsesRawPrefixAndPreservesShortcuts()
        tests.testBackspaceAndModeSwitchEndCapitalizedWord()
        tests.testRawReturnUsesCompositionAndOriginalASCII()
        tests.testProgrammerPunctuationAndCandidateShortcuts()
        try tests.testTypingOptionsDefaultOffAndRoundTrip()
        print("10 Swift typing tests passed")
    }
}

private func expect(_ condition: Bool, file: StaticString = #file, line: UInt = #line) {
    precondition(condition, "Expected condition to hold", file: file, line: line)
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #file, line: UInt = #line) {
    precondition(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
}

private func expectNil<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) {
    precondition(value == nil, "Expected nil", file: file, line: line)
}

private func expectPresent<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) {
    precondition(value != nil, "Expected a value", file: file, line: line)
}

private func unwrap<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) -> T {
    guard let value else { preconditionFailure("Expected a value", file: file, line: line) }
    return value
}
