using System.Text;
using System.Text.Json;
using TypeFlow.Core;

internal static class LearningV010Tests
{
    private static void Check(bool condition, string description)
    {
        if (!condition) throw new Exception(description);
    }

    internal static void Run()
    {
        CheckSpeculativeAutoPhrase();
        CheckMisselectionTrackerAndRollback();
        CheckExplicitControlsAndResetStamps();
        CheckDecayContextNgramsAndScene();
        CheckConsecutivePhraseTracker();
        CheckMixedTermsAndShortAsciiGuard();
        CheckTypingMetricsStoreAndPrivacy();
        Console.WriteLine("Learning v0.10 adaptive tracker, control, and metrics tests passed.");
    }

    private static void CheckSpeculativeAutoPhrase()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-spec-");
        try
        {
            double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            var ranker = new LocalCandidateReranker(Path.Combine(temp.FullName, "learning_cache.json"));

            ranker.RegisterSpeculativePhrase("rengongzhineng", "人工智能", now);
            Check(ranker.IsSpeculative("rengongzhineng", "人工智能"), "Registered phrase marked speculative");

            var (choices, _) = ranker.RankPage(
                ["人工职能", "人工只能", "人工之能"],
                "rengongzhineng", "", null, "", personalize: true, _ => true, recall: true, nowSeconds: now + 1);
            int specIndex = Array.IndexOf(choices, "人工智能");
            Check(choices.Length >= 2 && choices[0] == "人工职能",
                "Speculative phrase must NEVER displace existing Top-1");
            Check(specIndex is >= 1 and <= 4,
                $"Speculative phrase must appear in slots 2..5 (got index {specIndex})");

            // Active commit promotes speculative phrase out of speculative set and allows Top-1
            ranker.Record("rengongzhineng", "人工智能", rank: 2, previous: "", nowSeconds: now + 2);
            Check(!ranker.IsSpeculative("rengongzhineng", "人工智能"), "Active commit promotes speculative phrase");
            var promotedOrder = ranker.Rank(["人工职能", "人工智能"], "rengongzhineng", "", nowSeconds: now + 3);
            Check(promotedOrder[0] == 1, "Promoted phrase can rank Top-1 after active commit");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckMisselectionTrackerAndRollback()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-misselect-");
        try
        {
            var tracker = new MisselectionTracker();
            tracker.RecordCommit("shi", "事实", rank: 1, prevText: "这是", nowSeconds: 100.0);
            tracker.RecordBackspace(1, nowSeconds: 101.0);
            Check(tracker.ConsumeCorrectionIfMatched("shi", "实时", nowSeconds: 102.0) == null,
                "Partial tail delete must not trigger misselection");

            tracker.RecordBackspace(1, nowSeconds: 102.5);
            Check(tracker.ConsumeCorrectionIfMatched("shishi", "实时", nowSeconds: 103.0) == null,
                "Different code retype must not trigger misselection");

            var signal = tracker.ConsumeCorrectionIfMatched("shi", "实时", nowSeconds: 104.0);
            Check(signal != null && signal.Code == "shi" && signal.WrongText == "事实" &&
                  signal.RightText == "实时" && signal.WrongRank == 1 && signal.PrevText == "这是",
                "Full-word delete + same-code reselection triggers misselection signal");
            Check(tracker.ConsumeCorrectionIfMatched("shi", "时事", nowSeconds: 104.5) == null,
                "Misselection signal consumed only once");

            // Verify rollback and demotion in LocalCandidateReranker
            double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            var ranker = new LocalCandidateReranker(Path.Combine(temp.FullName, "learning_cache.json"));
            ranker.Record("shi", "事实", rank: 2, previous: "这是", category: "chat", nowSeconds: now);
            ranker.RecordMisselect(signal!.Code, signal.WrongText, signal.RightText,
                signal.WrongRank, signal.PrevText, "chat", nowSeconds: now + 1);
            Check(ranker.Rank(["事实", "实时"], "shi", "这是", category: "chat", nowSeconds: now + 2)[0] == 1,
                "RecordMisselect demotes wrong text and boosts right text");

            // Reset clears pending state without false trigger
            tracker.RecordCommit("ce", "测", rank: 1, prevText: "", nowSeconds: 200.0);
            tracker.RecordBackspace(1, nowSeconds: 201.0);
            tracker.Reset();
            Check(tracker.ConsumeCorrectionIfMatched("ce", "策", nowSeconds: 202.0) == null,
                "Reset must prevent false misselection trigger");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckExplicitControlsAndResetStamps()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-controls-");
        try
        {
            double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            string cachePath = Path.Combine(temp.FullName, "learning_cache.json");
            var ranker = new LocalCandidateReranker(cachePath);

            // Pin / Unpin
            ranker.PinLocal("ceshi", "策士", now);
            Check(ranker.IsPinned("ceshi", "策士"), "PinLocal sets pinned state");
            Check(ranker.Rank(["测试", "策士"], "ceshi", "", nowSeconds: now + 1)[0] == 1, "Pinned term wins Top-1");
            ranker.UnpinLocal("ceshi", now + 2);
            Check(!ranker.IsPinned("ceshi", "策士"), "UnpinLocal clears pinned state");
            Check(ranker.Rank(["测试", "策士"], "ceshi", "", nowSeconds: now + 3)[0] == 0, "Unpinned restores baseline");

            // Demote & ResetDefault
            ranker.Record("shuru", "输入", rank: 2, previous: "", nowSeconds: now + 10);
            ranker.DemoteLocal("shuru", "输入", now + 11);
            Check(ranker.Rank(["输入", "舒如"], "shuru", "", nowSeconds: now + 12)[0] == 1, "Demote pushes term down");
            ranker.ResetLocal("shuru", "输入", now + 13);
            Check(ranker.Rank(["输入", "舒如"], "shuru", "", nowSeconds: now + 14)[0] == 0,
                "ResetDefault clears demotion and restores baseline");

            // BlockContext does NOT block word globally
            ranker.Record("jiaban", "加班", rank: 2, previous: "今天", nowSeconds: now + 20);
            ranker.BlockContextLocal("今天", "加班", now + 21);
            Check(ranker.IsContextBlocked("今天", "加班"), "BlockContextLocal marks context pair blocked");
            Check(!ranker.IsBlocked("jiaban", "加班"), "BlockContext must NOT block word globally");
            Check(!ranker.TopNextTerms("今天", 5).Contains("加班"), "Blocked context omitted from TopNextTerms");
            Check(ranker.Rank(["家班", "加班"], "jiaban", "明天", nowSeconds: now + 22)[0] == 1,
                "Word remains boosted in non-blocked context");

            // Cross-device reset_stamps prunes stale local cache
            ranker.Record("xiangmu", "项目", rank: 2, previous: "", nowSeconds: now + 30);
            Check(ranker.Rank(["详目", "项目"], "xiangmu", "", nowSeconds: now + 31)[0] == 1,
                "Local boost active before cross-device reset_stamp");
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 50,
                reset_stamps = new Dictionary<string, long>
                {
                    ["xiangmu\t项目"] = (long)Math.Ceiling(now + 100)
                }
            }));
            Check(ranker.Rank(["详目", "项目"], "xiangmu", "", nowSeconds: now + 101)[0] == 0,
                "Cross-device reset_stamps prunes stale local boost");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckDecayContextNgramsAndScene()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-decay-");
        try
        {
            double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            var ranker = new LocalCandidateReranker(Path.Combine(temp.FullName, "learning_cache.json"));

            // Short-term 24h vs long-term 30d decay
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new
            {
                version = 1,
                unigram_boost = new { haochi = new object[][] { ["号池", 2.5] } }
            }));
            ranker.Record("haochi", "好吃", rank: 2, previous: "", nowSeconds: now);
            ranker.Record("haochi", "好吃", rank: 2, previous: "", nowSeconds: now + 1);
            Check(ranker.Rank(["号池", "好吃"], "haochi", "", nowSeconds: now + 60)[0] == 1,
                "Short-term hot boost lets recent term beat synced competitor");
            Check(ranker.Rank(["号池", "好吃"], "haochi", "", nowSeconds: now + 3 * 86400)[0] == 0,
                "After 3 days, 24h short-term boost decays below competitor");
            Check(ranker.Rank(["好持", "好吃"], "haochi", "", nowSeconds: now + 3 * 86400)[0] == 1,
                "30d long-term boost remains active after 3 days");

            // Multi-word context (context_ngrams up to 12 chars)
            ranker.Record("moxing", "模型", rank: 2, previous: "智能", prevContext: "我们正在训练人工智能", nowSeconds: now);
            Check(ranker.TopNextTerms("我们正在训练人工智能", 5).Contains("模型"),
                "Multi-word context_ngrams surfaced in TopNextTerms");
            Check(ranker.Rank(["磨行", "模型"], "moxing", "", prevContext: "我们正在训练人工智能", nowSeconds: now + 1)[0] == 1,
                "Multi-word context_ngrams boosts matching candidate");

            // App-category scene preferences
            ranker.Record("daima", "代码", rank: 2, previous: "", category: "code", nowSeconds: now);
            ranker.Record("daima", "代码", rank: 2, previous: "", category: "code", nowSeconds: now + 1);
            ranker.Record("daima", "代买", rank: 2, previous: "", category: "chat", nowSeconds: now);
            ranker.Record("daima", "代买", rank: 2, previous: "", category: "chat", nowSeconds: now + 1);
            Check(ranker.Rank(["代买", "代码"], "daima", "", category: "code", nowSeconds: now + 2)[0] == 1,
                "Code scene prefers 代码");
            Check(ranker.Rank(["代码", "代买"], "daima", "", category: "chat", nowSeconds: now + 2)[0] == 1,
                "Chat scene prefers 代买");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckConsecutivePhraseTracker()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-chain-");
        try
        {
            var tracker = new ConsecutivePhraseTracker(Path.Combine(temp.FullName, "phrases.json"));

            // Non-contiguous chains (reset or > 8s gap) must NOT form a phrase
            for (int i = 0; i < 4; i++)
            {
                double t = 100.0 + i * 30.0;
                Check(tracker.RecordCommit("rengong", "人工", t).Count == 0, "Single segment does not promote");
                tracker.ResetChain();
                Check(tracker.RecordCommit("zhineng", "智能", t + 1.0).Count == 0, "Post-reset segment does not chain");
                Check(tracker.RecordCommit("moxing", "模型", t + 12.0).Count == 0, "Timed-out segment does not chain");
            }

            // 3-segment contiguous chain promotes on 3rd occurrence
            bool promoted3Seg = false;
            for (int round = 0; round < 3; round++)
            {
                double baseT = 500.0 + round * 20.0;
                tracker.ResetChain();
                tracker.RecordCommit("rengong", "人工", baseT);
                tracker.RecordCommit("zhineng", "智能", baseT + 1.0);
                var promoted = tracker.RecordCommit("moxing", "模型", baseT + 2.0);
                if (round < 2)
                {
                    Check(!promoted.Any(p => p.Phrase == "人工智能模型"),
                        "3-segment phrase must not promote before threshold");
                }
                else
                {
                    promoted3Seg = promoted.Any(p => p.Code == "rengongzhinengmoxing" && p.Phrase == "人工智能模型");
                }
            }
            Check(promoted3Seg, "Contiguous 3-segment chain promotes 人工智能模型");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckMixedTermsAndShortAsciiGuard()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-mixed-");
        try
        {
            double now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
            var ranker = new LocalCandidateReranker(Path.Combine(temp.FullName, "learning_cache.json"));

            // Mixed CJK-English term
            Check(MixedInputHelper.IsValidPersonalTerm("TypeFlow输入法"), "Mixed CJK-English term accepted");
            ranker.Record("typeflow", "TypeFlow输入法", rank: 2, previous: "", nowSeconds: now);
            Check(ranker.SuggestPersonalTerms("typeflow", 2).Contains("TypeFlow输入法"),
                "Mixed CJK-English term recalled in SuggestPersonalTerms");
            Check(ranker.Rank(["其他词", "TypeFlow输入法"], "typeflow", "", nowSeconds: now + 1)[0] == 1,
                "Mixed CJK-English term boosted in Rank");

            // Short ASCII anti-hijack (tf, ai, go)
            Check(MixedInputHelper.IsShortASCIIGuarded("tf", "tf") &&
                  MixedInputHelper.IsShortASCIIGuarded("ai", "AI") &&
                  MixedInputHelper.IsShortASCIIGuarded("go", "Go"),
                "Short ASCII terms detected by guard");

            foreach (var (code, ascii, han) in new[] { ("tf", "tf", "投放"), ("ai", "AI", "爱"), ("go", "Go", "购") })
            {
                ranker.Record(code, ascii, rank: 2, previous: "", nowSeconds: now);
                ranker.Record(code, ascii, rank: 2, previous: "", nowSeconds: now + 1);
                Check(ranker.Rank([han, ascii], code, "", nowSeconds: now + 2)[0] == 0,
                    $"Short ASCII '{ascii}' must not hijack '{han}' for code '{code}'");
                Check(!ranker.SuggestPersonalTerms(code, 2).Contains(ascii),
                    $"Short ASCII '{ascii}' must not be auto-suggested");
            }

            // Explicit pin overrides short-ASCII guard
            ranker.PinLocal("ai", "AI", now + 5);
            Check(ranker.Rank(["爱", "AI"], "ai", "", nowSeconds: now + 6)[0] == 1,
                "Explicit pin overrides short-ASCII guard");
        }
        finally
        {
            temp.Delete(true);
        }
    }

    private static void CheckTypingMetricsStoreAndPrivacy()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-v010-metrics-");
        try
        {
            string metricsPath = Path.Combine(temp.FullName, "metrics.json");
            var store = new TypingMetricsStore(metricsPath);

            store.RecordCommit("juemiyuanwenceshi", "绝密原文测试", rank: 0, wasRecalled: false, wasLearned: false, savedKeystrokes: 0);
            store.RecordCommit("wcq", "王楚淇", rank: 1, wasRecalled: true, wasLearned: true, savedKeystrokes: 6);
            store.RecordCommit("TypeFlow", "TypeFlow", rank: 0, wasRecalled: false, wasLearned: true, savedKeystrokes: 0);

            for (int i = 1; i <= 20; i++)
            {
                store.RecordCandidateGeneration(
                    i % 2 == 0 ? "wcq" : "juemiyuanwenceshi",
                    "SecretApp.exe",
                    i % 2 == 0 ? "王楚淇" : "绝密原文测试",
                    latencyMs: i,
                    hadInitialsRecall: i % 2 == 0);
            }

            store.RecordQuickDeleteRetype();
            store.RecordLearnedCorrectionOrBlock();

            var snap = store.Snapshot();
            Check(snap.TotalCommits == 3, "TotalCommits aggregated");
            Check(Math.Abs(snap.Top1HitRate - 2.0 / 3.0) < 0.001, "Top1HitRate computed");
            Check(Math.Abs(snap.Page1HitRate - 1.0) < 0.001, "Page1HitRate computed");
            Check(Math.Abs(snap.ManualReselectionRate - 1.0 / 3.0) < 0.001, "ManualReselectionRate computed");
            Check(snap.QuickDeleteRetypes == 1 && snap.QuickDeletePerThousand > 300.0, "QuickDeleteRetypes computed");
            Check(snap.SavedKeystrokes == 6, "SavedKeystrokes aggregated");
            Check(Math.Abs(snap.LatencyP50Ms - 10.0) < 0.001 && Math.Abs(snap.LatencyP95Ms - 19.0) < 0.001,
                $"Latency P50/P95 expected 10/19, got {snap.LatencyP50Ms}/{snap.LatencyP95Ms}");
            Check(snap.ByMode[InputModeBucket.Full].Commits == 1 &&
                  snap.ByMode[InputModeBucket.Initials].Commits == 1 &&
                  snap.ByMode[InputModeBucket.Mixed].Commits == 1,
                "Mode breakdown counts Full/Initials/Mixed");

            // Privacy check: serialized JSON must contain NO raw text, pinyin, or app names
            Check(File.Exists(metricsPath), "Metrics file persisted");
            var rawJson = File.ReadAllText(metricsPath, Encoding.UTF8);
            foreach (var forbidden in new[] { "绝密原文测试", "juemiyuanwenceshi", "SecretApp", "王楚淇", "wcq", "nihao", "TypeFlow" })
                Check(!rawJson.Contains(forbidden, StringComparison.OrdinalIgnoreCase),
                    $"Metrics JSON leaked forbidden string: {forbidden}");

            // Reset clears all counters and latency ring
            store.Reset();
            var afterReset = store.Snapshot();
            Check(afterReset.TotalCommits == 0 && afterReset.QuickDeleteRetypes == 0 &&
                  afterReset.SavedKeystrokes == 0 && afterReset.LatencyP50Ms == 0.0 && afterReset.LatencyP95Ms == 0.0,
                "Reset clears all metrics");
        }
        finally
        {
            temp.Delete(true);
        }
    }
}
