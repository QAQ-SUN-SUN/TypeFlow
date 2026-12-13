import Foundation
import Testing
@testable import TypeFlow

struct V090ParityTests {
    private static let sampleBaseSchema = """
    schema:
      schema_id: typeflow_pinyin
      name: TypeFlow 全拼
      dependencies:
        - melt_eng
        - typeflow_user

    engine:
      translators:
        - script_translator
        - table_translator@typeflow_user

    speller:
      alphabet: zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA
      initials: zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA
      delimiter: " '"
      algebra:
        - derive/^([nl])ve$/$1ue/
        # 常见盲打顺手错拼纠错
        - derive/ong$/on/

    # 主翻译器：雾凇拼音词库 + 本地 n-gram 整句模型
    translator:
      dictionary: rime_ice
      prism: typeflow_pinyin
    """

    /// Minimal Rime speller/algebra interpreter to mathematically verify xform/derive/erase/xlit rules.
    private static func evaluateAlgebra(_ rules: [String], on syllable: String) -> Set<String> {
        var forms: Set<String> = [syllable]
        for rule in rules {
            let parts = rule.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            switch parts[0] {
            case "erase":
                guard let regex = try? NSRegularExpression(pattern: parts[1]) else { continue }
                forms = Set(forms.filter { form in
                    let range = NSRange(form.startIndex..<form.endIndex, in: form)
                    return regex.firstMatch(in: form, range: range) == nil
                })
            case "xform":
                guard parts.count >= 3, let regex = try? NSRegularExpression(pattern: parts[1]) else { continue }
                var next = Set<String>()
                for form in forms {
                    let range = NSRange(form.startIndex..<form.endIndex, in: form)
                    let replaced = regex.stringByReplacingMatches(in: form, range: range, withTemplate: parts[2])
                    next.insert(replaced)
                }
                forms = next
            case "derive":
                guard parts.count >= 3, let regex = try? NSRegularExpression(pattern: parts[1]) else { continue }
                var next = forms
                for form in forms {
                    let range = NSRange(form.startIndex..<form.endIndex, in: form)
                    let replaced = regex.stringByReplacingMatches(in: form, range: range, withTemplate: parts[2])
                    if replaced != form {
                        next.insert(replaced)
                    }
                }
                forms = next
            case "xlit":
                guard parts.count >= 3 else { continue }
                let src = Array(parts[1])
                let dst = Array(parts[2])
                var map: [Character: Character] = [:]
                for (a, b) in zip(src, dst) { map[a] = b }
                forms = Set(forms.map { form in
                    String(form.map { map[$0] ?? $0 })
                })
            default:
                continue
            }
        }
        return forms
    }

    @Test func configBackwardCompatibilityAndDefaults() throws {
        let decoded = try JSONDecoder().decode(TypeFlowConfig.self, from: Data("{}".utf8))
        #expect(decoded.pinyinScheme == .quanpin)
        #expect(decoded.fuzzyZhChSh == true)
        #expect(decoded.fuzzyNasal == true)
        #expect(decoded.fuzzyLN == false)
        #expect(decoded.fuzzyFH == false)
        #expect(decoded.fuzzyRL == false)
        #expect(decoded.fuzzyIangUang == false)
        #expect(decoded.enableEmojiSuggestions == true)

        var updated = decoded
        updated.pinyinScheme = .flypy
        updated.fuzzyZhChSh = false
        updated.fuzzyLN = true
        updated.fuzzyFH = true
        updated.fuzzyRL = true
        updated.fuzzyIangUang = true
        updated.enableEmojiSuggestions = false

        let roundTripped = try JSONDecoder().decode(TypeFlowConfig.self, from: JSONEncoder().encode(updated))
        #expect(roundTripped == updated)
        #expect(roundTripped.fuzzyPinyinOptions == FuzzyPinyinOptions(
            zhChSh: false,
            nasal: true,
            ln: true,
            fh: true,
            rl: true,
            iangUang: true
        ))
    }

    @Test func fineGrainedFuzzyPinyinAndStrictOverride() {
        let typoPatch = """
        patch:
          speller/algebra/+:
            - derive/jintian$/jintain/
            - # invalid comment line
        """

        // Default quanpin: zh/ch/sh + nasal enabled, l/n, f/h, r/l, iang/uang disabled
        let defaultRules = RimeEngine.spellerAlgebra(
            scheme: .quanpin,
            strictPinyin: false,
            fuzzy: .default,
            typoPatch: typoPatch
        )
        #expect(defaultRules.contains("derive/^([zcs])h/$1/"))
        #expect(defaultRules.contains("derive/^([zcs])([^h])/$1h$2/"))
        #expect(defaultRules.contains("derive/([aei])n$/$1ng/"))
        #expect(defaultRules.contains("derive/([aei])ng$/$1n/"))
        #expect(defaultRules.contains("derive/ong$/on/"))
        #expect(defaultRules.contains("derive/jintian$/jintain/"))
        #expect(!defaultRules.contains("derive/^l/n/"))
        #expect(!defaultRules.contains("derive/^f/h/"))
        #expect(!defaultRules.contains("derive/^r/l/"))
        #expect(!defaultRules.contains("derive/([iu])an$/$1ang/"))

        // Toggle every fine-grained fuzzy option independently
        let customFuzzy = FuzzyPinyinOptions(
            zhChSh: false,
            nasal: false,
            ln: true,
            fh: true,
            rl: true,
            iangUang: true
        )
        let customRules = RimeEngine.spellerAlgebra(
            scheme: .quanpin,
            strictPinyin: false,
            fuzzy: customFuzzy,
            typoPatch: nil
        )
        #expect(!customRules.contains("derive/^([zcs])h/$1/"))
        #expect(!customRules.contains("derive/([aei])n$/$1ng/"))
        #expect(!customRules.contains("derive/ong$/on/"))
        #expect(customRules.contains("derive/^l/n/"))
        #expect(customRules.contains("derive/^n/l/"))
        #expect(customRules.contains("derive/^f/h/"))
        #expect(customRules.contains("derive/^h/f/"))
        #expect(customRules.contains("derive/^r/l/"))
        #expect(customRules.contains("derive/^l/r/"))
        #expect(customRules.contains("derive/([iu])an$/$1ang/"))
        #expect(customRules.contains("derive/([iu])ang$/$1an/"))

        // Strict pinyin suppresses ALL fuzzy, common typo, and learned typo rules
        let allFuzzy = FuzzyPinyinOptions(
            zhChSh: true,
            nasal: true,
            ln: true,
            fh: true,
            rl: true,
            iangUang: true
        )
        let strictRules = RimeEngine.spellerAlgebra(
            scheme: .quanpin,
            strictPinyin: true,
            fuzzy: allFuzzy,
            typoPatch: typoPatch
        )
        #expect(strictRules.contains("derive/^([nl])ve$/$1ue/"))
        #expect(strictRules.contains("abbrev/^([a-z]).+$/$1/"))
        #expect(!strictRules.contains("derive/^([zcs])h/$1/"))
        #expect(!strictRules.contains("derive/([aei])n$/$1ng/"))
        #expect(!strictRules.contains("derive/ong$/on/"))
        #expect(!strictRules.contains("derive/^l/n/"))
        #expect(!strictRules.contains("derive/^f/h/"))
        #expect(!strictRules.contains("derive/^r/l/"))
        #expect(!strictRules.contains("derive/([iu])an$/$1ang/"))
        #expect(!strictRules.contains("derive/ao$/oa/"))
        #expect(!strictRules.contains("derive/jintian$/jintain/"))
    }

    @Test func shuangpinFlypyAlgebraMappings() {
        let rules = RimeEngine.spellerAlgebra(scheme: .flypy, strictPinyin: false)
        let schema = RimeEngine.prepareSchema(Self.sampleBaseSchema, scheme: .flypy, strictPinyin: false, usePersonal: false)
        #expect(schema.contains("name: TypeFlow 小鹤双拼"))
        #expect(!schema.contains("table_translator@typeflow_user"))
        #expect(!RimeEngine.spellerAlphabet(for: .flypy).contains(";"))

        #expect(Self.evaluateAlgebra(rules, on: "ni").contains("ni"))
        #expect(Self.evaluateAlgebra(rules, on: "hao").contains("hc"))
        #expect(Self.evaluateAlgebra(rules, on: "zhong").contains("vs"))
        #expect(Self.evaluateAlgebra(rules, on: "guo").contains("go"))
        #expect(Self.evaluateAlgebra(rules, on: "shuang").contains("ul"))
        #expect(Self.evaluateAlgebra(rules, on: "shang").contains("uh"))
        #expect(Self.evaluateAlgebra(rules, on: "ting").contains("tk"))
        #expect(Self.evaluateAlgebra(rules, on: "kuai").contains("kk"))
        #expect(Self.evaluateAlgebra(rules, on: "xue").contains("xt"))
        #expect(Self.evaluateAlgebra(rules, on: "lve").contains("lt"))
        #expect(Self.evaluateAlgebra(rules, on: "lv").contains("lv"))
        #expect(Self.evaluateAlgebra(rules, on: "xiong").contains("xs"))
        #expect(Self.evaluateAlgebra(rules, on: "chuan").contains("ir"))
        #expect(Self.evaluateAlgebra(rules, on: "lian").contains("lm"))
        #expect(Self.evaluateAlgebra(rules, on: "a").contains("aa"))
        #expect(Self.evaluateAlgebra(rules, on: "ang").contains("ah"))
        #expect(Self.evaluateAlgebra(rules, on: "eng").contains("eg"))
        #expect(Self.evaluateAlgebra(rules, on: "ai").contains("ai"))
        #expect(Self.evaluateAlgebra(rules, on: "er").contains("er"))
    }

    @Test func shuangpinZiranmaAlgebraMappings() {
        let rules = RimeEngine.spellerAlgebra(scheme: .ziranma, strictPinyin: false)
        let schema = RimeEngine.prepareSchema(Self.sampleBaseSchema, scheme: .ziranma, strictPinyin: false)
        #expect(schema.contains("name: TypeFlow 自然码双拼"))
        #expect(!RimeEngine.spellerAlphabet(for: .ziranma).contains(";"))

        #expect(Self.evaluateAlgebra(rules, on: "hao").contains("hk"))
        #expect(Self.evaluateAlgebra(rules, on: "zhong").contains("vs"))
        #expect(Self.evaluateAlgebra(rules, on: "shuang").contains("ud"))
        #expect(Self.evaluateAlgebra(rules, on: "shang").contains("uh"))
        #expect(Self.evaluateAlgebra(rules, on: "ting").contains("ty"))
        #expect(Self.evaluateAlgebra(rules, on: "kuai").contains("ky"))
        #expect(Self.evaluateAlgebra(rules, on: "xiao").contains("xc"))
        #expect(Self.evaluateAlgebra(rules, on: "lie").contains("lx"))
        #expect(Self.evaluateAlgebra(rules, on: "lin").contains("ln"))
        #expect(Self.evaluateAlgebra(rules, on: "ang").contains("ah"))
        #expect(Self.evaluateAlgebra(rules, on: "er").contains("er"))
    }

    @Test func shuangpinMSPYAlgebraMappings() {
        let rules = RimeEngine.spellerAlgebra(scheme: .mspy, strictPinyin: false)
        let schema = RimeEngine.prepareSchema(Self.sampleBaseSchema, scheme: .mspy, strictPinyin: false)
        #expect(schema.contains("name: TypeFlow 微软双拼"))
        #expect(schema.contains("alphabet: zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA;"))

        #expect(Self.evaluateAlgebra(rules, on: "ting").contains("t;"))
        #expect(Self.evaluateAlgebra(rules, on: "zhong").contains("vs"))
        #expect(Self.evaluateAlgebra(rules, on: "lv").contains("ly"))
        #expect(Self.evaluateAlgebra(rules, on: "nv").contains("ny"))
        #expect(Self.evaluateAlgebra(rules, on: "lve").contains("lv"))
        #expect(Self.evaluateAlgebra(rules, on: "lve").contains("lt"))
        #expect(Self.evaluateAlgebra(rules, on: "xue").contains("xt"))
        #expect(Self.evaluateAlgebra(rules, on: "shui").contains("uv"))
        #expect(Self.evaluateAlgebra(rules, on: "a").contains("oa"))
        #expect(Self.evaluateAlgebra(rules, on: "ai").contains("ol"))
        #expect(Self.evaluateAlgebra(rules, on: "an").contains("oj"))
        #expect(Self.evaluateAlgebra(rules, on: "ang").contains("oh"))
        #expect(Self.evaluateAlgebra(rules, on: "er").contains("or"))
    }

    @Test func shuangpinSogouAlgebraMappings() {
        let rules = RimeEngine.spellerAlgebra(scheme: .sogou, strictPinyin: false)
        let schema = RimeEngine.prepareSchema(Self.sampleBaseSchema, scheme: .sogou, strictPinyin: false)
        #expect(schema.contains("name: TypeFlow 搜狗双拼"))
        #expect(schema.contains("alphabet: zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA;"))

        #expect(Self.evaluateAlgebra(rules, on: "ting").contains("t;"))
        #expect(Self.evaluateAlgebra(rules, on: "zhong").contains("vs"))
        #expect(Self.evaluateAlgebra(rules, on: "lv").contains("lv"))
        #expect(Self.evaluateAlgebra(rules, on: "lv").contains("ly"))
        #expect(Self.evaluateAlgebra(rules, on: "lve").contains("lt"))
        #expect(Self.evaluateAlgebra(rules, on: "nve").contains("nt"))
        #expect(Self.evaluateAlgebra(rules, on: "xue").contains("xt"))
        #expect(Self.evaluateAlgebra(rules, on: "shui").contains("uv"))
        #expect(Self.evaluateAlgebra(rules, on: "er").contains("or"))
        #expect(Self.evaluateAlgebra(rules, on: "ang").contains("oh"))
    }

    @Test func emojiSuggesterLookupAndInjection() {
        #expect(EmojiSuggester.suggestions(forCandidateTexts: ["中国"]) == ["🇨🇳"])
        #expect(EmojiSuggester.suggestions(forCandidateTexts: ["美国"]) == ["🇺🇸"])
        #expect(EmojiSuggester.suggestions(forCandidateTexts: ["开心"]).contains("😊"))
        #expect(EmojiSuggester.suggestions(forCandidateTexts: ["笑死"]).contains("😂"))
        #expect(EmojiSuggester.suggestions(forCandidateTexts: [], compactCode: "qaq").contains("🥺"))

        let base = [
            RimeCandidateItem(id: 0, text: "中国", comment: ""),
            RimeCandidateItem(id: 1, text: "忠国", comment: ""),
            RimeCandidateItem(id: 2, text: "种过", comment: "")
        ]
        let injected = EmojiSuggester.inject(
            into: base,
            indexMap: [0, 1, 2],
            compactCode: "zhong guo",
            enabled: true
        )
        #expect(injected.items.map(\.text) == ["中国", "🇨🇳", "忠国", "种过"])
        #expect(injected.indexMap == [0, -1, 1, 2])
        #expect(injected.items[1].id == -1)

        // Disabled toggle leaves candidates untouched
        let disabled = EmojiSuggester.inject(
            into: base,
            indexMap: [0, 1, 2],
            compactCode: "zhong guo",
            enabled: false
        )
        #expect(disabled.items == base)
        #expect(disabled.indexMap == [0, 1, 2])

        // Blocked emoji is skipped
        let blocked = EmojiSuggester.inject(
            into: base,
            indexMap: [0, 1, 2],
            compactCode: "zhong guo",
            enabled: true,
            isBlocked: { $0 == "🇨🇳" }
        )
        #expect(blocked.items == base)
        #expect(blocked.indexMap == [0, 1, 2])
    }
}
