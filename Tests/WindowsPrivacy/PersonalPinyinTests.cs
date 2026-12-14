using System.Text.Json;
using TypeFlow.Core;

internal static class PersonalPinyinTests
{
    private static void Check(bool ok, string label)
    {
        if (!ok) throw new Exception(label);
    }

    internal static void Run()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-pinyin-");
        try
        {
            var path = Path.Combine(temp.FullName, "cache.json");
            var ranker = new LocalCandidateReranker(path);
            ranker.Record("wang chu qi", "王楚淇", 1, "");
            foreach (string input in new[] { "wcq", "wangcq", "wchuqi", "wangchuq", "wcqi", "w'chu'q", "WANGCQI" })
                Check(ranker.SuggestPersonalTerms(input).SequenceEqual(["王楚淇"]), $"Recall {input}");
            foreach (string input in new[] { "wq", "wacq", "wchuqu", "wchq", "wangchqi", "wangchuqia" })
                Check(ranker.SuggestPersonalTerms(input).Length == 0, $"Invalid reading {input}");
            ranker.Record("wcq", "王楚淇", 2, "");
            ranker.Record("wangcq", "王楚淇", 2, "");
            ranker = new(path);
            Check(ranker.Rank(["王初七", "王楚淇"], "wangchuqi", "")[0] == 1, "Unique reverse feedback");
            Check(ranker.Rank(["甲", "乙", "丙", "王楚淇"], "wangchuqi", "")[0] == 0, "No alias double counting");
            ranker.Record("xc", "行程", 2, "");
            Check(ranker.SuggestPersonalTerms("xingcheng").Length == 0, "Never invent readings");
            ranker.Record("xian", "西安", 2, "");
            Check(ranker.SuggestPersonalTerms("xa").Contains("西安"), "Syllable count disambiguates xian");
            Check(LocalCandidateReranker.ExtractInitials("nihao", "你好啊") == null, "Reject padded reading");
            Check(LocalCandidateReranker.ExtractInitials("xx yy", "西安") == null, "Reject malformed syllables");

            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 1,
                unigram_boost = new
                {
                    wangchunqiu = new object[][] { ["王春秋", 1.5] },
                    chongqing = new object[][] { ["重庆", 0.4] },
                    zhongqing = new object[][] { ["重庆", 0.4] },
                    changle = new object[][] { ["长乐", 0.4] },
                    changluo = new object[][] { ["长乐", 0.4] },
                    cl = new object[][] { ["长乐", 5.0] }
                },
                context_bigrams = new Dictionary<string, object[][]> { ["今天"] = [["王春秋", 0.999], ["弱词", 0.79]] }
            }));
            Check(ranker.TopNextTerms("今天").SequenceEqual(["王春秋"]), "Keep slightly decayed pairs");
            ranker.Record("cq", "重庆", 2, "");
            Check(ranker.Rank(["虫情", "重庆"], "chongqing", "")[0] == 1 &&
                ranker.Rank(["钟情", "重庆"], "zhongqing", "")[0] == 0, "Different readings isolated");
            Check(ranker.Rank(["常乐", "长乐"], "changle", "")[0] == 0, "Ambiguous initial stays exact");
            ranker.Record("wangchuqi", "王楚淇", 2, "");
            ranker.Record("wangchuqi", "王楚淇", 2, "");
            var page = ranker.RankPage(["我出去", "王春秋"], "wcq", "今天", null, "", true, _ => true, true);
            Check(page.Choices.SequenceEqual(["王春秋", "王楚淇", "我出去"]) &&
                page.Indices.SequenceEqual([1, -2, 0]), "Context wins and native index is preserved");
            Check(ranker.RankPage(["我出去", "王春秋"], "wcq", "今天", null, "", false, _ => true, true)
                .Choices.SequenceEqual(["我出去", "王春秋"]), "Disabled learning skips ranking and injection");
            Check(ranker.RankPage(["我出去"], "wcq", "今天", null, "", true, w => w != "王春秋", true)
                .Choices.SequenceEqual(["王楚淇", "我出去"]), "Excluded terms not injected");
            var hints = new SessionPreferences();
            hints.Record("chat", "kafei", "咖啡", "今天");
            ranker.BlockLocalTerm("天气");
            var predictions = NextWordPredictor.Predict("今天", ranker, hints, "chat", personalize: false);
            Check(predictions.Length > 0 && !predictions.Intersect(["王春秋", "咖啡", "天气"]).Any(),
                "Curated predictions retain blocks while personalization is off");
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { version = 2, deleted_ids = new[] { "wangchuqi\t王楚淇" } }));
            Check(new LocalCandidateReranker(path).SuggestPersonalTerms("wchuqi").Length == 0,
                "Deleting full source invalidates derived forms after reload");
            Check(new LocalCandidateReranker(Path.Combine(temp.FullName, "other.json")).SuggestPersonalTerms("wcq").Length == 0,
                "Scopes do not share indexes");
            Console.WriteLine("Personal pinyin tests passed.");
        }
        finally { temp.Delete(true); }
    }
}
