import XCTest
@testable import TypeFlow

final class TypingLearningStateTests: XCTestCase {
    func testCapitalizedWordPassesThroughUntilBoundary() {
        for boundary in [" ", ".", ",", "[", "\r", "\t"] {
            var state = CapitalizedWordState()
            XCTAssertEqual(state.handle("M", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
            for letter in "acBook2" {
                XCTAssertEqual(state.handle(String(letter), backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
            }
            XCTAssertEqual(state.handle(boundary, backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
            XCTAssertEqual(state.handle("w", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        }
    }

    func testCamelCaseUsesRawPrefixAndPreservesShortcuts() {
        var state = CapitalizedWordState()
        XCTAssertEqual(state.handle("o", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        XCTAssertEqual(state.handle("H", backspace: false, hasShortcutModifier: false, isComposing: true, rawInput: "git"), .start(rawPrefix: "git"))
        XCTAssertEqual(state.handle("u", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
        XCTAssertEqual(state.handle("V", backspace: false, hasShortcutModifier: true, isComposing: false, rawInput: nil), .passThrough)
        XCTAssertEqual(state.handle("w", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        XCTAssertEqual(state.handle("A", backspace: false, hasShortcutModifier: true, isComposing: false, rawInput: nil), .rime)
        XCTAssertEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: true, rawInput: "ni'hao"), .rime)
    }

    func testBackspaceAndModeSwitchEndCapitalizedWord() {
        var state = CapitalizedWordState()
        XCTAssertEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
        XCTAssertEqual(state.handle(nil, backspace: true, hasShortcutModifier: false, isComposing: false, rawInput: nil), .passThrough)
        XCTAssertEqual(state.handle("n", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
        XCTAssertEqual(state.handle("A", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .start(rawPrefix: nil))
        state.reset()
        XCTAssertEqual(state.handle("n", backspace: false, hasShortcutModifier: false, isComposing: false, rawInput: nil), .rime)
    }

    func testRawReturnUsesCompositionAndOriginalASCII() {
        XCTAssertTrue(TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: true, flags: []))
        XCTAssertTrue(!TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: false, flags: []))
        XCTAssertTrue(!TypingKeyPolicy.commitsRawOnReturn(isChinese: false, isComposing: true, flags: []))
        XCTAssertTrue(!TypingKeyPolicy.commitsRawOnReturn(isChinese: true, isComposing: true, flags: [.option]))
        XCTAssertEqual(TypingKeyPolicy.rawASCII(input: "localhost", preedit: "lo cal host"), "localhost")
        XCTAssertEqual(TypingKeyPolicy.rawASCII(input: "ni'hao", preedit: "你好"), "ni'hao")
        XCTAssertEqual(TypingKeyPolicy.rawASCII(input: nil, preedit: "ni hao"), "nihao")
        XCTAssertNil(TypingKeyPolicy.rawASCII(input: nil, preedit: "你好"))
    }

    func testProgrammerPunctuationAndCandidateShortcuts() {
        for key in "`~/\\|<>[]{}" {
            XCTAssertEqual(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: false), String(key))
            XCTAssertNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: false, hasShortcutModifier: false))
            XCTAssertNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: true))
        }
        for key in ",.?!:、" {
            XCTAssertNil(TypingKeyPolicy.programmerPunctuation(String(key), enabled: true, hasShortcutModifier: false))
        }
        XCTAssertEqual(TypingKeyPolicy.candidateShortcut("[", keyCode: 33, flags: []), .character(.first))
        XCTAssertEqual(TypingKeyPolicy.candidateShortcut("]", keyCode: 30, flags: []), .character(.last))
        XCTAssertEqual(TypingKeyPolicy.candidateShortcut(nil, keyCode: 51, flags: [.shift]), .delete)
        XCTAssertEqual(TypingKeyPolicy.candidateShortcut(nil, keyCode: 117, flags: [.control]), .delete)
        XCTAssertNil(TypingKeyPolicy.candidateShortcut("{", keyCode: 33, flags: [.shift]))
        XCTAssertNil(TypingKeyPolicy.candidateShortcut("[", keyCode: 33, flags: [.command]))
    }

    func testTypingOptionsDefaultOffAndRoundTrip() throws {
        var config = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        XCTAssertTrue(!config.enableProgrammerPunctuation)
        XCTAssertTrue(!config.enableShiftSpaceFullShape)
        config.enableProgrammerPunctuation = true
        config.enableShiftSpaceFullShape = true
        let saved = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(TypeFlowConfig.self, from: saved), config)
    }

    func testCharacterEdgesPreserveGraphemeClusters() {
        XCTAssertEqual(CandidateCharacterEdge.first.character(in: "𠮷野"), "𠮷")
        XCTAssertEqual(CandidateCharacterEdge.last.character(in: "家👩🏽‍💻"), "👩🏽‍💻")
        XCTAssertEqual(CandidateCharacterEdge.first.character(in: "字"), "字")
        XCTAssertEqual(CandidateCharacterEdge.last.character(in: "字"), "字")
        XCTAssertNil(CandidateCharacterEdge.first.character(in: ""))
    }

    func testHalfWidthAfterASCIIDigitsAndReset() {
        var state = NumericPunctuationState()
        var normalized = ""
        for key in "192.168.1.1" {
            let text = state.halfWidth(String(key), preedit: nil) ?? String(key)
            normalized += text
            if key == "." {
                XCTAssertNotNil(state.halfWidth(".", preedit: nil))
            }
            state.observe(text)
        }
        XCTAssertEqual(normalized, "192.168.1.1")
        XCTAssertEqual(state.halfWidth(":", preedit: nil), ":")
        XCTAssertEqual(state.halfWidth(",", preedit: nil), ",")
        XCTAssertNil(state.halfWidth(".", preedit: "拼音"))
        state.observe("３")
        XCTAssertNil(state.halfWidth(".", preedit: nil))
        XCTAssertEqual(state.halfWidth(",", preedit: "12"), ",")
        state.observe(nil)
        XCTAssertNil(state.halfWidth(".", preedit: nil))
        state.observe("地址")
        XCTAssertNil(state.halfWidth(":", preedit: nil))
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
        XCTAssertEqual(beforeDelete.indexMap, [1, 0, 2])

        reranker.blockLocalTerm("误词")
        reranker.recordLocalCommit(code: "wuci", text: "误词", rank: 2, prevText: "前文")
        XCTAssertTrue(reranker.isBlocked(text: "误词"))

        let reloaded = LocalCandidateReranker(cacheURL: cache)
        XCTAssertTrue(reloaded.isBlocked(text: "误词"))
        reloaded.applySyncedBundle(
            version: 2,
            unigramBoost: ["wuci": [["误词", 30.0], ["正确", 10.0]]],
            contextBigrams: ["前文": [["误词", 30.0]]],
            tombstones: ["shili\t示例": Int(Date().timeIntervalSince1970)]
        )
        XCTAssertEqual(reloaded.rerank(candidates: candidates, code: "wuci", prevText: "前文").indexMap, [1, 2])
        XCTAssertEqual(reloaded.rerank(candidates: candidates, code: "shi'li", prevText: "").indexMap, [1])
        XCTAssertTrue(reloaded.rerank(candidates: [candidates[0]], code: "wuci", prevText: "").items.isEmpty)
        XCTAssertTrue(reloaded.isBlocked(code: "wuci", text: "误词"))
        reloaded.applySyncedBundle(version: 3, unigramBoost: [:], contextBigrams: [:],
                                  tombstones: ["误词": Int(Date().timeIntervalSince1970)])
        XCTAssertTrue(reloaded.isBlocked(text: "误词"))
        reloaded.applySyncedBundle(version: 4, unigramBoost: [:], contextBigrams: [:], tombstones: [:])
        XCTAssertFalse(reloaded.isBlocked(text: "误词"))
    }

    func testRetypeDraftsAreBoundedAndExpireWithinFifteenSeconds() throws {
        let first = try XCTUnwrap(RetypeDraft(text: "打开主机", code: "da kai zhu ji"))
        let second = try XCTUnwrap(RetypeDraft(text: "关闭主机", code: "guan bi zhu ji"))
        var buffer = RetypeDraftBuffer()
        buffer.append(first, at: 1)
        buffer.append(second, at: 2)
        XCTAssertEqual(buffer.recent(at: 16), [first, second])
        XCTAssertEqual(buffer.recent(at: 16.1), [second])
        XCTAssertTrue(buffer.recent(at: 17.1).isEmpty)

        buffer.append(first, at: 20)
        for offset in 1...6 {
            buffer.append(second, at: 20 + Double(offset))
        }
        XCTAssertEqual(buffer.recent(at: 26), Array(repeating: second, count: 6))
        XCTAssertNil(RetypeDraft(text: "混入123456", code: "hun ru"))
        XCTAssertNil(RetypeDraft(text: "打开主机", code: "sk-example123"))
    }
}
