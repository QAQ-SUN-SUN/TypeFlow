using System.Text.Json;
using TypeFlow.Core;

internal static class LocalInputTests
{
    internal static async Task Run()
    {
        static void Check(bool condition, string description)
        {
            if (!condition) throw new Exception(description);
        }
        var temporary = Directory.CreateTempSubdirectory("TypeFlow-local-");
        var path = temporary.FullName;
        try
        {
            var now = new DateTime(2026, 12, 11, 8, 5, 0);
            Check(OfflineTools.Calendar("rq", now) == "2026-12-11" && OfflineTools.Calendar("sj", now) == "08:05" &&
                  OfflineTools.Calendar("xq", now) == "星期五", "Calendar");
            Check(OfflineTools.Calculate("-2+3*4.5/-2") == "-8.75" && OfflineTools.Calculate("1/0") == null &&
                  OfflineTools.Calculate("1..2") == null, "Calculator");
            Check(TsfIpcServer.CandidateIndex(0xff0d, 2) == -1 && TsfIpcServer.CandidateIndex(' ', 2) == 2 &&
                  TsfIpcServer.CandidateIndex('1', 2) == 0, "Return must bypass highlighted candidates");
            Check(OfflineTools.UseAscii('.', false, true) && OfflineTools.UseAscii(':', false, true) &&
                  OfflineTools.UseAscii(',', false, true) && !OfflineTools.UseAscii('.', false, false) &&
                  OfflineTools.UseAscii('!', true, false), "Punctuation");
            Check(OfflineTools.Trim("词语", "ci yu", false) == ("词", "ci") &&
                  OfflineTools.Trim("词语", "ci'yu", true) == ("语", "yu") &&
                  OfflineTools.Trim("词语", "ciyu", true) == ("语", "yu"), "Trim");
            var target = new LocalTarget(10, 20, 30);
            Check(target.Matches(10, 20, 30) && !target.Matches(11, 20, 30) &&
                  !target.Matches(10, 21, 30) && !target.Matches(10, 20, 31) &&
                  !default(LocalTarget).Matches(0, 0, 0), "Focus/context isolation");
            var clock = new LocalSessionClock();
            Check(clock.Advance(target, 10, 20, 32, out var changed) && changed, "First context");
            Check(!clock.Advance(target, 11, 20, 33, out _), "Focus moved before reply");
            clock.End();
            Check(!clock.Advance(target, 10, 20, 36, out _), "Stale after returning to same HWND");
            Check(clock.Advance(new(10, 20, 40), 10, 20, 41, out changed) && changed &&
                !clock.Advance(target, 10, 20, 42, out _), "Late result from previous context");
            Check(clock.Advance(new(11, 21, 50), 11, 21, 51, out changed) && changed &&
                !clock.Advance(new(11, 21, 50), 11, 21, 51, out _), "Window switch and duplicate key");
            string cache = Path.Combine(path, "learning_cache.json");
            var ranker = new LocalCandidateReranker(cache);
            Check(ranker.Rank(["词", "词语"], "cy", "")[0] == 1, "Initials");
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new {
                unigram_boost = new { da = new object[][] { ["答", 5.0] } },
                context_bigrams = new Dictionary<string, object[][]> { ["问"] = [["答", 6.0]] }
            }));
            Check(ranker.Rank(["打", "答"], "da", "")[0] == 1 && ranker.Rank(["打", "答"], "", "问")[0] == 1, "Host weights");
            ranker.Record("ci", "词", 2, "新");
            ranker.Record("ci", "词", 2, "新");
            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { version = 2 }));
            Check(new LocalCandidateReranker(cache).Rank(["次", "词"], "ci", "新")[0] == 1, "Durable learning across sync");

            ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { deleted_ids = new[] { "ci\t词" } }));
            Check(new LocalCandidateReranker(cache).Rank(["次", "词"], "ci", "新")[0] == 0, "Synced deletion removes local boosts");

            string templates = Path.Combine(AppContext.BaseDirectory, "rime");
            var schema = File.ReadAllText(Path.Combine(templates, "typeflow_pinyin.schema.yaml"));
            const string patch = "    - derive/fud$/fu/\n    - bogus";
            var strict = RimeEngine.PrepareSchema(schema, true, patch);
            var relaxed = RimeEngine.PrepareSchema(schema, false, patch);
            Check(!strict.Contains("derive/ong$/on/") && !strict.Contains("fud") && strict.Contains("abbrev/") &&
                relaxed.Contains("derive/fud$/fu/") && !relaxed.Contains("bogus"), "Strict pinyin preprocessing");

            using var engine = new RimeEngine([path], Path.Combine(path, "user"), templates, () => false);
            await Deploy(engine);
            Check(!engine.Ready && engine.Key('n') == null && engine.Status.Contains("DLL"), "Cloud fallback when DLL absent");

            var sharedData = Directory.CreateDirectory(Path.Combine(path, "data")).FullName;
            File.WriteAllText(Path.Combine(sharedData, "default.yaml"), "config_version: '1'");
            File.WriteAllText(Path.Combine(sharedData, "rime_ice.dict.yaml"), "");
            var library = Path.Combine(path, "rime.dll");
            File.WriteAllText(library, "invalid test fixture");
            await Deploy(engine);
            Check(!engine.Ready && engine.Key('n') == null, "Cloud fallback when DLL cannot load");
            File.Delete(library);

            if (Environment.GetEnvironmentVariable("TYPEFLOW_TEST_RIME_DLL") is string dll)
            {
                File.Copy(dll, Path.Combine(path, "rime.dll"));
                Directory.CreateDirectory(Path.Combine(path, "user"));
                File.WriteAllText(Path.Combine(path, "user", "typeflow_user.dict.yaml"),
                    "---\nname: typeflow_user\nversion: '1'\nsort: by_weight\n...\n同步词\ttong bu ci\t1000\n");
                var data = Directory.CreateDirectory(Path.Combine(path, "data")).FullName;
                File.WriteAllText(Path.Combine(data, "default.yaml"), "config_version: '1'\nkey_binder: {bindings: []}\npunctuator: {half_shape: {}}\nrecognizer: {patterns: {}}\nschema_list:\n  - schema: typeflow_pinyin\n");
                File.WriteAllText(Path.Combine(data, "rime_ice.dict.yaml"), "---\nname: rime_ice\nversion: '1'\nsort: by_weight\n...\n你好\tni hao\t100\n你\tni\t99\n好\thao\t99\n");
                File.AppendAllLines(Path.Combine(data, "rime_ice.dict.yaml"),
                    "是时事实十师诗试石市式史世使识士视室".Select((word, i) => $"{word}\tshi\t{100 - i}"));
                File.WriteAllText(Path.Combine(data, "melt_eng.dict.yaml"), "---\nname: melt_eng\nversion: '1'\nsort: by_weight\n...\nhello\thello\t1\n");
                File.Copy(Path.Combine(templates, "typeflow_shortcodes.schema.yaml"), Path.Combine(data, "melt_eng.schema.yaml"));
                File.WriteAllText(Path.Combine(data, "melt_eng.schema.yaml"), File.ReadAllText(Path.Combine(data, "melt_eng.schema.yaml")).Replace("typeflow_shortcodes", "melt_eng"));
                await Deploy(engine);
                Check(engine.Ready, engine.Status);
                RimeEngine.Output? result = null;
                foreach (char key in "nihao") result = engine.Key(key);
                Check(result?.Items.Contains("你好") == true, "Native Rime lookup");
                Check(engine.Key(0xff0d) is { Commit: "nihao", Preedit: "" }, "Return commits unsegmented raw input");
                foreach (char key in "nihaox") engine.Key(key);
                engine.Key(0xff08);
                Check(engine.Key(0xff0d)?.Commit == "nihao", "Return respects backspace");
                foreach (char key in "localhost") engine.Key(key);
                Check(engine.Key(0xff0d)?.Commit == "localhost", "Return preserves English words");
                foreach (char key in "TypeFlow") result = engine.Key(key);
                Check(result?.Preedit == "TypeFlow" && engine.Key(0xff0d)?.Commit == "TypeFlow",
                    "Mixed-case composition and raw commit");
                foreach (char key in "shi") engine.Key(key);
                var second = engine.Key('+');
                Check(second is { Page: 1, PageSize: 5, Commit: "", Items.Length: >= 2 } &&
                    CompositionLearning.DisplayRank(second.Page, second.PageSize, 0) == 6, "Actual second-page display rank");
                Check(engine.Key('2', asciiPunct: true)?.Commit == second!.Items[1],
                    "Number selects from visible page even when punctuation preference changes");
                foreach (char key in "shi") engine.Key(key);
                Check(engine.Key('=')?.Page == 1 && engine.Key(0xff56)?.Page == 2, "Page twice");
                var back = engine.Key('-');
                Check(back is { Page: 1, Commit: "" } && engine.Key('1')?.Commit == back.Items[0],
                    "Minus returns to the previous page");
                foreach (char key in "shinihao") engine.Key(key);
                var prefix = engine.Key('+');
                Check(prefix is { Page: 1, Commit: "", Items.Length: > 0 }, "Page through a longer phrase");
                var partial = engine.Key('1');
                Check(partial is { Commit: "" } && partial.Preedit.StartsWith(prefix!.Items[0]) &&
                      partial.Preedit.Replace(" ", "").EndsWith("nihao"), "Select a prefix without committing the suffix");
                engine.SetComposing(false);
                foreach (char key in "nihao") engine.Key(key);
                Check(engine.Key(' ')?.Commit == "你好", "Space still selects Chinese");
                foreach (char key in "nihao") engine.Key(key);
                engine.Redeploy();
                Check(engine.Ready && engine.Key('1')?.Commit == "你好", "Idle-safe deploy and native commit");
                engine.SetComposing(false);
                await WaitReady(engine);
                foreach (char key in "tongbuci") result = engine.Key(key);
                Check(result?.Items.Contains("同步词") == true, "Synced dictionary survived redeployment");
                Console.WriteLine("Official x64 Rime deployed, committed 你好 and loaded the synced dictionary after redeployment.");
            }
        }
        finally { temporary.Delete(true); }
        Console.WriteLine("Local input, focus, fallback and ranking checks passed.");
    }
    private static async Task Deploy(RimeEngine engine)
    {
        engine.Redeploy();
        await WaitReady(engine);
    }
    private static async Task WaitReady(RimeEngine engine)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        while (engine.Status == "正在部署") await Task.Delay(10, timeout.Token);
    }
}
