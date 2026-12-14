import Foundation

enum NextWordPredictor {
    static func shouldShow(after word: String, config: TypeFlowConfig) -> Bool {
        config.enableNextWordPrediction && ShortLearning.word(word, limit: 6)
    }

    static let curatedNextWords: [String: [String]] = [
        // 2-char conversational contexts
        "今天": ["天气", "晚上", "早上", "去", "真", "有", "也", "不"],
        "明天": ["见", "去", "有", "再", "早上", "晚上", "一起"],
        "昨天": ["晚上", "去", "已经", "刚", "还"],
        "现在": ["就", "在", "去", "可以", "已经", "有", "还", "有点"],
        "已经": ["好了", "可以", "开始", "完成", "发", "收到", "在", "很"],
        "应该": ["可以", "没问题", "会", "是", "不", "还"],
        "可以": ["呀", "的", "吗", "啊", "先", "直接", "一起"],
        "不要": ["紧", "说", "去", "怕", "忘记", "太", "这样"],
        "没有": ["啊", "问题", "办法", "收到", "关系", "时间", "看到"],
        "不是": ["的", "吧", "很", "说", "吗", "这个"],
        "真的": ["吗", "假的", "很", "好", "太", "非常", "不错"],
        "喜欢": ["你", "的", "这", "吃", "看", "吗"],
        "觉得": ["很", "还行", "可以", "不错", "挺", "怎么样", "有点"],
        "知道": ["了", "吗", "呀", "的", "怎么", "哪里"],
        "希望": ["能", "可以", "大家", "一切", "明天"],
        "需要": ["的", "我", "先", "再", "什么", "帮忙"],
        "谢谢": ["你", "啦", "大家", "老板", "关心"],
        "你好": ["呀", "吗", "啊", "请问"],
        "好的": ["呀", "没问题", "谢谢", "收到", "那", "我"],
        "不好": ["意思", "看", "吃", "说", "吧"],
        "怎么": ["样", "了", "办", "说", "会", "回事", "这么"],
        "什么": ["时候", "意思", "情况", "问题", "鬼", "东西"],
        "一起": ["去", "吃", "看", "玩", "吧", "聊"],
        "一下": ["吧", "啊", "哦", "再", "看看", "就行"],
        "非常": ["好", "感谢", "不错", "棒", "喜欢", "方便"],
        "特别": ["好", "棒", "喜欢", "方便", "快", "多"],
        "其实": ["我", "还", "可以", "就是", "也", "没"],
        "但是": ["我", "感觉", "还是", "有点", "现在"],
        "如果": ["有", "可以", "需要", "没问题", "不行"],
        "因为": ["我", "这个", "之前", "现在", "太"],
        "所以": ["我", "就", "还是", "先", "才"],
        "我们": ["一起", "先", "可以", "再", "去", "也"],
        "你们": ["那边", "可以", "先", "什么时候", "也"],
        "他们": ["也", "已经", "说", "都", "在"],
        "这个": ["可以", "不错", "问题", "版本", "功能", "方案"],
        "那个": ["时候", "地方", "可以", "我", "也"],
        "最近": ["怎么样", "忙", "有点", "在", "还好"],
        "准备": ["好了", "去", "开始", "一下", "做"],
        "开始": ["了", "吧", "工作", "测试", "之前"],
        "完成": ["了", "之后", "再", "啦"],
        "收到": ["了", "谢谢", "马上", "啦"],
        "马上": ["就", "好", "发", "过去", "到", "看"],
        "回头": ["见", "再说", "聊", "发你"],
        "晚上": ["好", "见", "吃什么", "有空", "一起"],
        "早上": ["好", "起来", "去", "见"],
        "下午": ["好", "见", "有空", "开会", "去"],
        // 1-char high-frequency conversational contexts
        "你": ["好", "们", "的", "说", "看", "在", "有", "先"],
        "我": ["们", "的", "也", "觉得", "想", "要", "在", "先"],
        "他": ["们", "的", "说", "也", "在", "已经", "还"],
        "她": ["的", "说", "也", "在", "很", "们"],
        "这": ["个", "里", "样", "次", "边", "么", "种"],
        "那": ["个", "里", "样", "边", "就", "我", "么"],
        "好": ["的", "呀", "吧", "啊", "像", "看", "吃", "了"],
        "不": ["是", "要", "会", "知道", "错", "用", "行", "好"],
        "没": ["有", "事", "关系", "问题", "办法", "看到", "收到"],
        "很": ["好", "快", "多", "不错", "棒", "方便", "开心"],
        "太": ["好了", "棒了", "快了", "强了", "多", "晚了"],
        "真": ["的", "好", "棒", "快", "不错", "厉害"],
        "都": ["可以", "是", "有", "好", "在", "没问题"],
        "也": ["可以", "是", "好", "行", "不错", "有"],
        "就": ["是", "好", "行", "这样", "可以", "在"],
        "在": ["哪", "家", "公司", "忙", "吗", "这里"],
        "去": ["哪", "看", "吃", "一下", "吧", "了"],
        "来": ["了", "吧", "看", "一下", "不及"],
        "看": ["看", "一下", "起来", "到", "完了", "不见"],
        "听": ["见", "说", "歌", "懂", "起来", "了"],
        "说": ["的", "一下", "实话", "不定", "了", "吗"],
        "想": ["要", "去", "吃", "看", "问", "一下"],
        "要": ["不要", "不", "去", "的", "先", "吗"],
        "会": ["不会", "的", "更好", "比较", "有点"],
        "能": ["不能", "够", "用", "看", "直接"],
        "发": ["给", "我", "你", "一下", "布", "现"],
        "给": ["我", "你", "大家", "他", "一下"],
        "谢": ["谢", "啦"],
        "对": ["不起", "啊", "的", "了", "呀"],
        "请": ["问", "稍等", "看", "确认"],
        "欢": ["迎", "乐"],
        "开": ["心", "始", "发", "会", "门", "车"],
        "中": ["国", "文", "心", "间", "午"],
        "大": ["家", "概", "小", "部分", "佬"],
        "小": ["时", "伙伴", "问题", "心", "米"],
        "多": ["少", "久", "谢", "一点", "了"],
        "早": ["安", "上好", "点", "就"],
        "晚": ["安", "上好", "点", "上"],
        "吃": ["饭", "了吗", "什么", "完", "好"],
        "喝": ["水", "咖啡", "奶茶", "茶", "酒"],
        "睡": ["觉", "了吗", "着", "醒"]
    ]

    static func predict(
        after previous: String,
        reranker: LocalCandidateReranker = .shared,
        personalized: Bool = true,
        sessionHints: SessionPreferences? = nil,
        category: String = "",
        limit: Int = 5
    ) -> [String] {
        guard limit > 0 else { return [] }
        let trimmed = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Extract uninterrupted trailing CJK context (up to 12 Han chars)
        var trailingScalars: [UnicodeScalar] = []
        for scalar in trimmed.unicodeScalars.reversed() {
            if (0x4E00...0x9FFF).contains(scalar.value) {
                trailingScalars.append(scalar)
                if trailingScalars.count == 12 { break }
            } else {
                break
            }
        }
        guard !trailingScalars.isEmpty else { return [] }

        let cjkChars = trailingScalars.reversed().map(Character.init)
        let cjkTail = String(cjkChars)
        let tail2: String? = cjkChars.count >= 2 ? String(cjkChars.suffix(2)) : nil
        let tail1 = String(cjkChars.suffix(1))

        var results: [String] = []
        var seen = Set<String>()

        func isContextBlockedAny(_ term: String, context: String) -> Bool {
            if reranker.isContextBlocked(prevText: context, text: term) { return true }
            if context != cjkTail && reranker.isContextBlocked(prevText: cjkTail, text: term) { return true }
            if let t2 = tail2, t2 != context, t2 != cjkTail, reranker.isContextBlocked(prevText: t2, text: term) { return true }
            if tail1 != context, tail1 != cjkTail, tail1 != tail2, reranker.isContextBlocked(prevText: tail1, text: term) { return true }
            return false
        }

        func appendIfValid(_ term: String, context: String) {
            guard !term.isEmpty,
                  results.count < limit,
                  !reranker.isBlocked(text: term),
                  !isContextBlockedAny(term, context: context),
                  seen.insert(term).inserted else { return }
            results.append(term)
        }

        if personalized {
            // 1. Personal multi-word context n-gram & bigram history (up to 12 trailing CJK chars down to 1)
            for term in reranker.topNextTerms(after: cjkTail, limit: limit) {
                appendIfValid(term, context: cjkTail)
            }
            if trimmed != cjkTail {
                for term in reranker.topNextTerms(after: trimmed, limit: limit) {
                    appendIfValid(term, context: trimmed)
                }
            }

            // 2. Session-level transient hints
            if let hints = sessionHints {
                if let word = hints.nextWord(category: category, previous: cjkTail) {
                    appendIfValid(word, context: cjkTail)
                }
                if trimmed != cjkTail, let word = hints.nextWord(category: category, previous: trimmed) {
                    appendIfValid(word, context: trimmed)
                }
                if let t2 = tail2, t2 != cjkTail, let word = hints.nextWord(category: category, previous: t2) {
                    appendIfValid(word, context: t2)
                }
            }
        }

        // 3. Curated 2-char conversational continuations
        if let t2 = tail2, let list = curatedNextWords[t2] {
            for term in list {
                appendIfValid(term, context: t2)
            }
        }

        // 4. Curated 1-char conversational continuations
        if let list = curatedNextWords[tail1] {
            for term in list {
                appendIfValid(term, context: tail1)
            }
        }

        return results
    }
}
