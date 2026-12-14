using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using TypeFlow.Core;

internal static class TypingExperienceTests
{
    private static void Check(bool condition, string description)
    {
        if (!condition) throw new Exception(description);
    }

    internal static async Task Run()
    {
        CheckInitialsAndBlocking();
        PersonalPinyinTests.Run();
        CheckNextWordPrediction();
        CheckOfflineSpacingAndAutoPair();
        CheckConfigParity();
        await CheckBlockTermPrivacyAsync();
        Console.WriteLine("Typing experience parity tests (initials, blocking, next-word, spacing, auto-pair) passed.");
    }

    private static void CheckInitialsAndBlocking()
    {
        // ExtractInitials deterministic cases
        Check(LocalCandidateReranker.ExtractInitials("wang chu qi", "王楚淇") == "wcq", "Space-delimited initials");
        Check(LocalCandidateReranker.ExtractInitials("xi'an", "西安") == "xa", "Apostrophe-delimited initials");
        Check(LocalCandidateReranker.ExtractInitials("wangchuqi", "王楚淇") == "wcq", "Compact full-pinyin initials");
        Check(LocalCandidateReranker.ExtractInitials("wcq", "王楚淇") == null, "Already-initials rejected");
        Check(LocalCandidateReranker.ExtractInitials("ni", "你") == null, "Single character rejected");
        Check(LocalCandidateReranker.ExtractInitials("hello", "hello") == null, "Non-CJK rejected");
        Check(LocalCandidateReranker.ExtractInitials("nihao", "你好啊") == null, "Syllable count mismatch rejected");

        var temp = Directory.CreateTempSubdirectory("TypeFlow-typing-");
        try
        {
            string cache = Path.Combine(temp.FullName, "learning_cache.json");
            var ranker = new LocalCandidateReranker(cache);

            // Recording full-pinyin immediately boosts initials ranking and personal suggestions
            ranker.Record("wangchuqi", "王楚淇", 2, "");
            Check(ranker.Rank(["我出去", "王楚淇"], "wcq", "")[0] == 1, "Recorded full-pinyin boosts initials rank");
            var suggested = ranker.SuggestPersonalTerms("wcq", 2);
            Check(suggested.Length == 1 && suggested[0] == "王楚淇", "SuggestPersonalTerms recalls by initials");
            var suggestedExact = ranker.SuggestPersonalTerms("wangchuqi", 2);
            Check(suggestedExact.Length == 1 && suggestedExact[0] == "王楚淇", "SuggestPersonalTerms recalls by exact code");

            // Synced unigram_boost also populates initialsScores
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 10,
                unigram_boost = new { zhongguo = new object[][] { ["中国", 4.0] } },
                context_bigrams = new Dictionary<string, object[][]>
                {
                    ["今天"] = [["开会", 3.5], ["天气", 2.0]]
                }
            }));
            Check(ranker.Rank(["总共", "中国"], "zg", "")[0] == 1, "Bundle full-pinyin boosts initials rank");
            Check(ranker.SuggestPersonalTerms("zg", 2).SequenceEqual(["中国"]), "Bundle initials suggestion");

            var nextTerms = ranker.TopNextTerms("今天", 5);
            Check(nextTerms.SequenceEqual(["开会", "天气"]), "TopNextTerms ordered descending");

            // BlockLocalTerm removes immediately, survives reload & bundle sync
            ranker.BlockLocalTerm("王楚淇");
            Check(ranker.IsBlocked("wcq", "王楚淇") && ranker.IsBlocked("wangchuqi", "王楚淇"), "Blocked term detected");
            Check(ranker.SuggestPersonalTerms("wcq", 2).Length == 0, "Blocked term removed from suggestions");
            Check(ranker.Rank(["我出去", "王楚淇"], "wcq", "")[0] == 0, "Blocked term no longer boosted");

            var reloaded = new LocalCandidateReranker(cache);
            Check(reloaded.IsBlocked("wcq", "王楚淇"), "Local block survives restart");
            reloaded.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 11,
                unigram_boost = new { wangchuqi = new object[][] { ["王楚淇", 9.0] } }
            }));
            Check(reloaded.IsBlocked("wcq", "王楚淇") && reloaded.SuggestPersonalTerms("wcq", 2).Length == 0,
                "Local block survives bundle sync");

            reloaded.BlockLocalTerm("开会");
            Check(!reloaded.TopNextTerms("今天", 5).Contains("开会"), "Blocked term removed from TopNextTerms");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckNextWordPrediction()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-nextword-");
        try
        {
            string cache = Path.Combine(temp.FullName, "learning_cache.json");
            var ranker = new LocalCandidateReranker(cache);
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 1,
                context_bigrams = new Dictionary<string, object[][]>
                {
                    ["今天"] = [["加班", 5.0]]
                }
            }));

            var hints = new SessionPreferences();
            hints.Record("chat", "kafei", "咖啡", "今天");
            Check(hints.NextWord("chat", "今天") == "咖啡", "SessionPreferences.NextWord");

            var preds = NextWordPredictor.Predict("今天", ranker, hints, "chat", limit: 5);
            Check(preds.Length == 5 && preds[0] == "加班" && preds[1] == "咖啡" && preds[2] == "天气",
                "Prediction priority: ranker > session hints > curated");

            // 1-char suffix fallback
            var oneCharPreds = NextWordPredictor.Predict("大我", ranker, null, "", limit: 3);
            Check(oneCharPreds.Length == 3 && oneCharPreds[0] == "觉得", "1-char suffix fallback");

            // Blocked term is filtered out from curated predictions
            ranker.BlockLocalTerm("天气");
            var filtered = NextWordPredictor.Predict("今天", ranker, hints, "chat", limit: 5);
            Check(!filtered.Contains("天气"), "Blocked term filtered from predictions");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckOfflineSpacingAndAutoPair()
    {
        // Intra-string CJK-Latin spacing
        Check(OfflineTools.ApplyCjkSpacing("使用TypeFlow输入法") == "使用 TypeFlow 输入法", "Intra-string CJK-Latin spacing");
        Check(OfflineTools.ApplyCjkSpacing("第2版") == "第 2 版", "Intra-string CJK-digit spacing");
        Check(OfflineTools.ApplyCjkSpacing("TypeFlow2026") == "TypeFlow2026", "Pure ASCII unchanged");
        Check(OfflineTools.ApplyCjkSpacing("使用 TypeFlow") == "使用 TypeFlow", "No duplicate spaces");

        // Preceding-char boundary spacing
        Check(OfflineTools.ApplyCjkSpacing("测试", 'A') == " 测试", "Leading space after Latin");
        Check(OfflineTools.ApplyCjkSpacing("测试", '9') == " 测试", "Leading space after digit");
        Check(OfflineTools.ApplyCjkSpacing("API", '用') == " API", "Leading space after CJK");
        Check(OfflineTools.ApplyCjkSpacing("测试", ' ') == "测试", "No duplicate leading space");
        Check(OfflineTools.ApplyCjkSpacing("测试", '\0') == "测试", "No leading space when empty");

        // Skip URLs, emails, paths
        Check(OfflineTools.ApplyCjkSpacing("https://example.com/测试", '看') == "https://example.com/测试", "Skip URL");
        Check(OfflineTools.ApplyCjkSpacing("user@测试.com", '给') == "user@测试.com", "Skip email");
        Check(OfflineTools.ApplyCjkSpacing(@"C:\用户\文档", '在') == @"C:\用户\文档", "Skip Windows path");
        Check(OfflineTools.ApplyCjkSpacing("/usr/本地", '在') == "/usr/本地", "Skip Unix path");

        // Auto-pair punctuation
        Check(OfflineTools.TryAutoPair('(') == ("（）", 1), "Auto-pair ()");
        Check(OfflineTools.TryAutoPair('[') == ("【】", 1), "Auto-pair []");
        Check(OfflineTools.TryAutoPair('"') == ("“”", 1), "Auto-pair double quotes");
        Check(OfflineTools.TryAutoPair('\'') == ("‘’", 1), "Auto-pair single quotes");
        Check(OfflineTools.TryAutoPair('<') == ("《》", 1), "Auto-pair <>");
        Check(OfflineTools.TryAutoPair('.') == null, "Non-pair punctuation returns null");
    }

    private static void CheckConfigParity()
    {
        var defaults = TypeFlowConfig.CreateDefault();
        Check(defaults.EnableNextWordPrediction && defaults.EnableAutoPairPunctuation,
            "New typing experience config defaults");

        var legacy = JsonSerializer.Deserialize<TypeFlowConfig>("{}")!;
        Check(legacy.EnableNextWordPrediction && legacy.EnableAutoPairPunctuation,
            "Legacy JSON defaults enable new typing experience features");

        var modified = defaults.Clone();
        modified.EnableNextWordPrediction = false;
        modified.EnableAutoPairPunctuation = false;
        var cloned = modified.Clone();
        Check(!cloned.EnableNextWordPrediction && !cloned.EnableAutoPairPunctuation,
            "Clone preserves new typing experience settings");
    }

    private static async Task CheckBlockTermPrivacyAsync()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var cfg = TypeFlowConfig.CreateDefault();
        cfg.HostUrl = $"http://{listener.LocalEndpoint}";
        try
        {
            await HostClient.Shared.BlockTermAsync(cfg, "13800138000");
            throw new Exception("Sensitive term block request was sent");
        }
        catch (HostClientException ex) when (ex.Message.Contains("隐私保护")) { }
        Check(!listener.Pending(), "Sensitive BlockTermAsync must not connect");
    }
}
