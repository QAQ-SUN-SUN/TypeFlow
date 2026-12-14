namespace TypeFlow.Core;

internal static class NextWordPredictor
{
    private static readonly Dictionary<string, string[]> CuratedNextWords = new(StringComparer.Ordinal)
    {
        // Common 2-char conversational anchors
        ["今天"] = ["天气", "晚上", "下午", "上午", "怎么样"],
        ["明天"] = ["早上", "上午", "下午", "晚上", "再说"],
        ["昨天"] = ["晚上", "下午", "已经", "刚", "说的"],
        ["现在"] = ["就", "开始", "可以", "已经", "方便"],
        ["已经"] = ["完成", "好了", "发给", "收到", "开始"],
        ["可以"] = ["吗", "的", "直接", "先", "试试"],
        ["不要"] = ["紧", "忘记", "着急", "太", "这样"],
        ["没有"] = ["问题", "关系", "收到", "时间", "办法"],
        ["不是"] = ["很", "这样", "因为", "特别", "太"],
        ["真的"] = ["吗", "很", "不错", "太", "好"],
        ["喜欢"] = ["这个", "吃", "看", "玩", "听"],
        ["觉得"] = ["可以", "不错", "有点", "还是", "应该"],
        ["知道"] = ["了", "吗", "怎么", "哪里", "什么时候"],
        ["希望"] = ["能够", "可以", "一切", "大家", "明天"],
        ["需要"] = ["什么", "帮忙", "时间", "修改", "确认"],
        ["谢谢"] = ["你", "大家", "帮忙", "老板", "啦"],
        ["你好"] = ["请问", "呀", "在吗", "我想", "打扰"],
        ["好的"] = ["没问题", "收到", "谢谢", "那就", "辛苦"],
        ["不好"] = ["意思", "看", "吃", "说", "用"],
        ["怎么"] = ["办", "样", "了", "回事", "这么"],
        ["什么"] = ["时候", "意思", "情况", "东西", "问题"],
        ["一起"] = ["去", "吃饭", "看", "做", "玩"],
        ["一下"] = ["吧", "这个", "怎么", "可以吗", "谢谢"],
        ["非常"] = ["感谢", "好", "不错", "满意", "开心"],
        ["特别"] = ["好", "喜欢", "方便", "开心", "快"],
        ["其实"] = ["可以", "还好", "我也", "就是", "不太"],
        ["但是"] = ["我", "现在", "还是", "有点", "如果"],
        ["如果"] = ["可以", "有", "没有", "需要", "不行"],
        ["因为"] = ["我", "现在", "这个", "之前", "最近"],
        ["所以"] = ["我", "现在", "还是", "就", "可以"],
        ["应该"] = ["可以", "没问题", "很快", "不会", "是"],
        ["可能"] = ["需要", "会", "有点", "不太", "明天"],
        ["一定"] = ["要", "可以", "没问题", "会", "记得"],
        ["还是"] = ["算了", "可以", "需要", "先", "要"],
        ["或者"] = ["直接", "先", "明天", "换个", "我们"],
        ["刚才"] = ["已经", "忘了", "发了", "看了", "说的"],
        ["马上"] = ["好", "来", "出发", "处理", "发你"],
        ["继续"] = ["做", "吧", "加油", "推进", "看"],
        ["准备"] = ["好了", "开始", "出发", "一下", "做"],
        ["开始"] = ["吧", "工作", "了", "测试", "处理"],
        ["完成"] = ["了", "之后", "任务", "测试", "工作"],
        ["麻烦"] = ["你", "帮忙", "看一下", "发我", "了"],
        ["没关系"] = ["的", "慢慢来", "下次", "不用", "没事"],
        ["不好意思"] = ["打扰", "刚才", "久等", "晚了", "麻烦"],
        ["请问"] = ["一下", "这个", "怎么", "可以", "有"],
        ["稍微"] = ["等一下", "有点", "修改", "调整", "慢"],

        // Common 1-char conversational anchors
        ["我"] = ["觉得", "可以", "已经", "现在", "想"],
        ["你"] = ["好", "现在", "觉得", "可以", "看"],
        ["他"] = ["已经", "现在", "说", "应该", "在"],
        ["她"] = ["已经", "现在", "说", "应该", "在"],
        ["在"] = ["哪里", "这里", "忙", "家里", "公司"],
        ["这"] = ["个", "样", "次", "边", "里"],
        ["那"] = ["个", "样", "就", "边", "里"],
        ["很"] = ["好", "快", "不错", "开心", "方便"],
        ["都"] = ["可以", "好了", "没有", "一样", "行"],
        ["就"] = ["这样", "可以", "行", "好了", "现在"],
        ["要"] = ["不要", "去", "做", "看", "等"],
        ["想"] = ["问", "看", "去", "要", "吃"],
        ["去"] = ["哪里", "吃饭", "看看", "一下", "吧"],
        ["来"] = ["了", "吧", "这里", "看看", "一下"],
        ["看"] = ["一下", "看", "起来", "不到", "完了"],
        ["说"] = ["一下", "得对", "实话", "清楚", "了"],
        ["给"] = ["你", "我", "大家", "他", "发"],
        ["对"] = ["呀", "的", "不起", "了", "吗"],
        ["不"] = ["知道", "好意思", "行", "错", "用"]
    };

    private static string ExtractTrailingCjk(string text, int maxLen = 12)
    {
        if (string.IsNullOrEmpty(text)) return "";
        int end = text.Length;
        int start = end;
        while (start > 0 && end - start < maxLen && text[start - 1] is >= '\u4E00' and <= '\u9FFF')
            start--;
        return start < end ? text[start..end] : "";
    }

    internal static string[] Predict(
        string previous,
        LocalCandidateReranker ranker,
        SessionPreferences? hints,
        string category,
        int limit = 5, bool personalize = true, Func<string, bool>? allowed = null)
    {
        previous = (previous ?? "").Trim();
        if (previous.Length == 0 || limit <= 0) return [];

        var trailingCjk = ExtractTrailingCjk(previous, 12);
        var query = trailingCjk.Length > 0 ? trailingCjk : previous;

        var results = new List<string>(limit);
        var seen = new HashSet<string>(StringComparer.Ordinal);

        bool IsBlockedInContext(string candidate)
        {
            if (ranker.IsContextBlocked(previous, candidate)) return true;
            if (trailingCjk.Length > 0)
            {
                for (int len = trailingCjk.Length; len >= 1; len--)
                {
                    if (ranker.IsContextBlocked(trailingCjk[^len..], candidate))
                        return true;
                }
            }
            return false;
        }

        bool TryAdd(string? term)
        {
            if (results.Count >= limit) return false;
            var clean = (term ?? "").Trim();
            if (clean.Length == 0 || clean == previous || clean == query) return false;
            if (LocalPrivacyGate.IsSensitive(clean) || ranker.IsBlocked("", clean) || IsBlockedInContext(clean)) return false;
            if (!seen.Add(clean)) return false;
            results.Add(clean);
            return true;
        }

        if (personalize && allowed?.Invoke(previous) != false && allowed?.Invoke(query) != false &&
            !ranker.IsBlocked("", previous) && !ranker.IsBlocked("", query))
        {
            foreach (var term in ranker.TopNextTerms(query, limit))
                if (allowed?.Invoke(term) != false) TryAdd(term);
            if (results.Count < limit && !string.IsNullOrEmpty(category))
            {
                var hint = hints?.NextWord(category, previous) ??
                    (query != previous ? hints?.NextWord(category, query) : null);
                if (hint != null && allowed?.Invoke(hint) != false)
                    TryAdd(hint);
            }
        }

        // 3. Curated exact / 2-char suffix match
        if (results.Count < limit && query.Length > 2 && CuratedNextWords.TryGetValue(query, out var exact))
        {
            foreach (var term in exact)
                if (!TryAdd(term) && results.Count >= limit) break;
        }
        if (results.Count < limit && query.Length >= 2 &&
            CuratedNextWords.TryGetValue(query[^2..], out var twoChar))
        {
            foreach (var term in twoChar)
                if (!TryAdd(term) && results.Count >= limit) break;
        }

        // 4. Curated 1-char suffix match
        if (results.Count < limit && CuratedNextWords.TryGetValue(query[^1..], out var oneChar))
        {
            foreach (var term in oneChar)
                if (!TryAdd(term) && results.Count >= limit) break;
        }

        return results.ToArray();
    }
}
