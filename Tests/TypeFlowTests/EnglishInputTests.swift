import Foundation
import Testing
@testable import TypeFlow

struct EnglishInputTests {
    @Test func acceptedKeyWithoutVisibleOutputNeedsFallback() {
        #expect(!RimeKeyResult(handled: true, committedText: nil, snapshot: .empty).hasVisibleOutput)
        #expect(RimeKeyResult(handled: true, committedText: "n", snapshot: .empty).hasVisibleOutput)
    }

    @Test func onlyContiguousRecentUnmodifiedLettersCanRejoinComposition() throws {
        let first = try #require(PassthroughPrefix(previous: nil, letter: "n", selection: NSRange(location: 3, length: 0), time: 1))
        let next = try #require(PassthroughPrefix(previous: first, letter: "i", selection: NSRange(location: 4, length: 0), time: 1.1))
        #expect(next.text == "ni")
        #expect(next.range == NSRange(location: 3, length: 2))
        #expect(next.continues(at: NSRange(location: 5, length: 0), time: 1.2))
        #expect(!next.continues(at: NSRange(location: 4, length: 0), time: 1.2))
        #expect(!next.continues(at: NSRange(location: 5, length: 0), time: 3))
        #expect(PassthroughPrefix.letter("n", flags: []) == "n")
        #expect(PassthroughPrefix.letter("n", flags: [.command]) == nil)
        #expect(PassthroughPrefix.letter("N", flags: []) == nil)
    }

    @Test func englishSentenceAndWordBoundaries() {
        func type(_ before: String, capitalize: Bool = true, separate: Bool = false) -> EnglishInput {
            EnglishInput(before: before, atDocumentStart: true, letter: "h", capitalize: capitalize, separate: separate)
        }
        for start in ["", "OK. ", "Yes! ", "Why? ", "中文。", "Hello\n  "] {
            #expect(type(start).output == "H")
        }
        #expect(type("", capitalize: false).output == "h")
        #expect(type("Hello ").output == "h")
        #expect(type("Hello", separate: true).output == " h")
        #expect(type("Hello", separate: true).prefix == "h")
        #expect(type("word@ex").prefix.isEmpty)
        #expect(type("test.").output == "h")
        #expect(type("test.").prefix.isEmpty)
    }

    @Test func lexiconPreservesCaseAndSkipsMetadata() {
        let lexicon = EnglishLexicon(files: ["name: hidden\n...\n# ignored\nplasma\tplasma\nplasma\tplasma\t1\n"])
        #expect(lexicon.candidates("Hel").first == "Hello")
        #expect(lexicon.candidates("Plas") == ["Plasma"])
        #expect(lexicon.candidates("PLAS") == ["PLASMA"])
        #expect(lexicon.candidates("git").contains("GitHub"))
        #expect(lexicon.candidates("plasma").isEmpty)
        #expect(lexicon.candidates("h").isEmpty)
    }

    @Test func englishSettingsMigrateIndependentlyOfAISpacing() throws {
        let old = try JSONDecoder().decode(TypeFlowConfig.self, from: Data(#"{"addCJKSpacing":false}"#.utf8))
        #expect(old.englishAutoSpace && old.englishAutoCapitalize)
        #expect(!old.addCJKSpacing)
        var updated = old
        updated.englishAutoSpace = false
        updated.englishAutoCapitalize = false
        let restored = try JSONDecoder().decode(TypeFlowConfig.self, from: JSONEncoder().encode(updated))
        #expect(!restored.englishAutoSpace && !restored.englishAutoCapitalize)
    }
}
