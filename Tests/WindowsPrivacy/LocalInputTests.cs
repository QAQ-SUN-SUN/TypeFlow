using System.IO.Pipes;
using System.Text.Json;
using TypeFlow.Core;
using TypeFlow.Native;

internal static class LocalInputTests
{
    internal static async Task Run()
    {
        static void Check(bool condition, string description)
        {
            if (!condition) throw new Exception(description);
        }
        var temporary = Directory.CreateTempSubdirectory("TypeFlow-local-");
        Check(Win32Api.IsExclusivePresentation(0, 3) && !Win32Api.IsExclusivePresentation(0, 2) &&
              !Win32Api.IsExclusivePresentation(0, 5) && !Win32Api.IsExclusivePresentation(-1, 3), "Exclusive D3D only");
        _ = Win32Api.IsExclusivePresentation();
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
            Check(!RimeEngine.HasUserEntries([]) &&
                !RimeEngine.HasUserEntries(["---", "name: typeflow_user", "...", "  # comment\tignored", " "]) &&
                RimeEngine.HasUserEntries(["---", "import_tables:", "  - custom", "..."]) &&
                RimeEngine.HasUserEntries(["---", "...", "同步词\ttong bu ci\t1000"]),
                "Distinguish empty syncs from imported and inline dictionaries");
            var schema = File.ReadAllText(Path.Combine(templates, "typeflow_pinyin.schema.yaml"));
            const string patch = "    - derive/fud$/fu/\n    - bogus";
            var strict = RimeEngine.PrepareSchema(schema, true, patch);
            var relaxed = RimeEngine.PrepareSchema(schema, false, patch);
            Check(!strict.Contains("derive/ong$/on/") && !strict.Contains("fud") && strict.Contains("abbrev/") &&
                relaxed.Contains("derive/fud$/fu/") && !relaxed.Contains("bogus"), "Strict pinyin preprocessing");
            CheckParityFeatures(schema, patch);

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
            await CheckIdleFocus(engine);

            if (Environment.GetEnvironmentVariable("TYPEFLOW_TEST_RIME_DLL") is string dll)
            {
                File.Copy(dll, Path.Combine(path, "rime.dll"));
                Directory.CreateDirectory(Path.Combine(path, "user"));
                var dictionary = Path.Combine(path, "user", "typeflow_user.dict.yaml");
                const string empty = "---\nname: typeflow_user\nversion: '1'\nsort: by_weight\n...\n# No entries\n";
                File.WriteAllText(dictionary, empty);
                var data = Directory.CreateDirectory(Path.Combine(path, "data")).FullName;
                File.WriteAllText(Path.Combine(data, "default.yaml"), "config_version: '1'\nkey_binder: {bindings: []}\npunctuator: {half_shape: {}}\nrecognizer: {patterns: {}}\nschema_list:\n  - schema: typeflow_pinyin\n");
                File.WriteAllText(Path.Combine(data, "rime_ice.dict.yaml"), "---\nname: rime_ice\nversion: '1'\nsort: by_weight\n...\n你好\tni hao\t100\n你\tni\t99\n好\thao\t99\n");
                File.AppendAllLines(Path.Combine(data, "rime_ice.dict.yaml"),
                    "是时事实十师诗试石市式史世使识士视室".Select((word, i) => $"{word}\tshi\t{100 - i}"));
                File.WriteAllText(Path.Combine(data, "melt_eng.dict.yaml"), "---\nname: melt_eng\nversion: '1'\nsort: by_weight\n...\nhello\thello\t1\n");
                File.Copy(Path.Combine(templates, "typeflow_shortcodes.schema.yaml"), Path.Combine(data, "melt_eng.schema.yaml"));
                File.WriteAllText(Path.Combine(data, "melt_eng.schema.yaml"), File.ReadAllText(Path.Combine(data, "melt_eng.schema.yaml")).Replace("typeflow_shortcodes", "melt_eng"));
                RimeEngine.Output? result = null;
                async Task CheckEmptyDictionary()
                {
                    await Deploy(engine);
                    Check(engine.Ready, "Empty user dictionary: " + engine.Status);
                    Check(File.ReadAllText(dictionary) == empty, "Do not modify the synced dictionary");
                    foreach (char key in "nihao") result = engine.Key(key);
                    Check(result?.Items.Contains("你好") == true && engine.Key(' ')?.Commit == "你好",
                        "Base dictionary candidates and space commit with no personal entries");
                    foreach (char key in "tongbuci") result = engine.Key(key);
                    Check(result?.Items.Contains("同步词") != true, "Removed terms must not leak from a compiled table");
                    engine.Key(0xff1b);
                    engine.SetComposing(false);
                }
                await CheckEmptyDictionary();
                File.WriteAllText(dictionary, empty + "同步词\ttong bu ci\t1000\n");
                await Deploy(engine);
                Check(engine.Ready, engine.Status);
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
                engine.Key(0xff1b);
                engine.SetComposing(false);
                File.WriteAllText(dictionary, empty);
                await CheckEmptyDictionary();
                await CheckIdleFocus(engine);
                if (Environment.GetEnvironmentVariable("TYPEFLOW_TEST_COMMAND_CLIENTS") is string clients)
                    foreach (var client in clients.Split(';', StringSplitOptions.RemoveEmptyEntries))
                    {
                        await CheckNativeCommand(engine, client, false);
                        await CheckNativeCommand(engine, client, true);
                    }
                Console.WriteLine("Official x64 Rime deployed, committed 你好 and loaded the synced dictionary after redeployment.");
            }
        }
        finally { temporary.Delete(true); }
        Console.WriteLine("Local input, focus, fallback and ranking checks passed.");
    }
    private static void CheckParityFeatures(string schema, string patch)
    {
        static void Check(bool condition, string description)
        {
            if (!condition) throw new Exception(description);
        }

        // Config defaults, migration from legacy JSON, and Clone() parity
        var defaults = TypeFlowConfig.CreateDefault();
        Check(defaults.PreserveColloquial && defaults.PinyinScheme == PinyinSchemes.Quanpin &&
              defaults.FuzzyZhChSh && defaults.FuzzyNasal &&
              !defaults.FuzzyLN && !defaults.FuzzyFH && !defaults.FuzzyRL && !defaults.FuzzyIangUang &&
              defaults.EnableEmojiSuggestions && defaults.EnableClipboardSync, "Default parity config values");

        var legacy = JsonSerializer.Deserialize<TypeFlowConfig>("{}")!;
        Check(legacy.PreserveColloquial && PinyinSchemes.Normalize(legacy.PinyinScheme) == PinyinSchemes.Quanpin &&
              legacy.FuzzyZhChSh && legacy.FuzzyNasal && legacy.EnableEmojiSuggestions && legacy.EnableClipboardSync,
              "Legacy JSON config defaults");

        var modified = defaults.Clone();
        modified.PreserveColloquial = false;
        modified.PinyinScheme = "FLYPY";
        modified.FuzzyZhChSh = false;
        modified.FuzzyNasal = false;
        modified.FuzzyLN = true;
        modified.FuzzyFH = true;
        modified.FuzzyRL = true;
        modified.FuzzyIangUang = true;
        modified.EnableEmojiSuggestions = false;
        modified.EnableClipboardSync = false;
        var cloned = modified.Clone();
        Check(!cloned.PreserveColloquial && cloned.PinyinScheme == PinyinSchemes.Flypy &&
              !cloned.FuzzyZhChSh && !cloned.FuzzyNasal &&
              cloned.FuzzyLN && cloned.FuzzyFH && cloned.FuzzyRL && cloned.FuzzyIangUang &&
              !cloned.EnableEmojiSuggestions && !cloned.EnableClipboardSync, "Clone preserves parity settings");
        Check(PinyinSchemes.Normalize("unknown") == PinyinSchemes.Quanpin &&
              PinyinSchemes.Normalize("Ziranma") == PinyinSchemes.Ziranma &&
              PinyinSchemes.Normalize("MSPY") == PinyinSchemes.Mspy &&
              PinyinSchemes.Normalize("sogou") == PinyinSchemes.Sogou, "Scheme normalization");

        // Fine-grained fuzzy pinyin rules
        var noFuzzy = RimeEngine.PrepareSchema(schema, new RimeSchemaOptions(
            PinyinSchemes.Quanpin, StrictPinyin: false,
            FuzzyZhChSh: false, FuzzyNasal: false,
            FuzzyLN: false, FuzzyFH: false, FuzzyRL: false, FuzzyIangUang: false), patch);
        Check(noFuzzy.Contains("derive/ao$/oa/") && noFuzzy.Contains("derive/fud$/fu/") &&
              !noFuzzy.Contains("derive/ong$/on/") &&
              !noFuzzy.Contains("derive/^([zcs])h/$1/") &&
              !noFuzzy.Contains("derive/([ei])n$/$1ng/") &&
              !noFuzzy.Contains("derive/^l/n/") &&
              !noFuzzy.Contains("derive/^f/h/") &&
              !noFuzzy.Contains("derive/^r/l/") &&
              !noFuzzy.Contains("derive/([iu])an$/$1ang/"), "No fuzzy rules when all disabled");

        var allFuzzy = RimeEngine.PrepareSchema(schema, new RimeSchemaOptions(
            PinyinSchemes.Quanpin, StrictPinyin: false,
            FuzzyZhChSh: true, FuzzyNasal: true,
            FuzzyLN: true, FuzzyFH: true, FuzzyRL: true, FuzzyIangUang: true), patch);
        Check(allFuzzy.Contains("derive/^([zcs])h/$1/") && allFuzzy.Contains("derive/^([zcs])([^h])/$1h$2/") &&
              allFuzzy.Contains("derive/([ei])n$/$1ng/") && allFuzzy.Contains("derive/([^iu])an$/$1ang/") &&
              allFuzzy.Contains("derive/ong$/on/") &&
              allFuzzy.Contains("derive/^l/n/") && allFuzzy.Contains("derive/^n/l/") &&
              allFuzzy.Contains("derive/^f/h/") && allFuzzy.Contains("derive/^h/f/") &&
              allFuzzy.Contains("derive/^r/l/") && allFuzzy.Contains("derive/^l/r/") &&
              allFuzzy.Contains("derive/([iu])an$/$1ang/") && allFuzzy.Contains("derive/([iu])ang$/$1an/"),
              "All fine-grained fuzzy rules emitted");

        var strictAllFuzzy = RimeEngine.PrepareSchema(schema, new RimeSchemaOptions(
            PinyinSchemes.Quanpin, StrictPinyin: true,
            FuzzyZhChSh: true, FuzzyNasal: true,
            FuzzyLN: true, FuzzyFH: true, FuzzyRL: true, FuzzyIangUang: true), patch);
        Check(strictAllFuzzy.Contains("abbrev/") &&
              !strictAllFuzzy.Contains("derive/ong$/on/") &&
              !strictAllFuzzy.Contains("derive/^l/n/") &&
              !strictAllFuzzy.Contains("derive/fud$/fu/"), "Strict pinyin overrides all fuzzy and typo rules");

        // Double-pinyin (Shuangpin) algebra injection
        var flypy = RimeEngine.PrepareSchema(schema, RimeSchemaOptions.Default with { PinyinScheme = PinyinSchemes.Flypy }, patch);
        Check(flypy.Contains("xform/iu$/Q/") && flypy.Contains("xform/(.)ei$/$1W/") &&
              flypy.Contains("xform/ing$|uai$/K/") && flypy.Contains("xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/") &&
              !flypy.Contains("abbrev/") && !flypy.Contains("ZYXWVUTSRQPONMLKJIHGFEDCBA;"), "Flypy double-pinyin schema");

        var ziranma = RimeEngine.PrepareSchema(schema, RimeSchemaOptions.Default with { PinyinScheme = PinyinSchemes.Ziranma }, patch);
        Check(ziranma.Contains("xform/[iu]a$/W/") && ziranma.Contains("xform/ing$|uai$/Y/") &&
              ziranma.Contains("xform/(.)ai$/$1L/") && !ziranma.Contains("ZYXWVUTSRQPONMLKJIHGFEDCBA;"), "Ziranma double-pinyin schema");

        var mspy = RimeEngine.PrepareSchema(schema, RimeSchemaOptions.Default with { PinyinScheme = PinyinSchemes.Mspy }, patch);
        Check(mspy.Contains("xform/^([aoe])(.*)$/O$1$2/") && mspy.Contains("xform/ing$/;/") &&
              mspy.Contains("derive/^([nl])ve$/$1V/") && mspy.Contains("ZYXWVUTSRQPONMLKJIHGFEDCBA;"), "MSPY double-pinyin schema");

        var sogou = RimeEngine.PrepareSchema(schema, RimeSchemaOptions.Default with { PinyinScheme = PinyinSchemes.Sogou }, patch);
        Check(sogou.Contains("xform/^([aoe])(.*)$/O$1$2/") && sogou.Contains("xform/ing$/;/") &&
              sogou.Contains("derive/^([nl])v$/$1V/") && !sogou.Contains("derive/^([nl])ve$/$1V/") &&
              sogou.Contains("ZYXWVUTSRQPONMLKJIHGFEDCBA;"), "Sogou double-pinyin schema");

        // Emoji suggester & candidate injection
        var flag = EmojiSuggester.Suggest(["中国", "忠国"], "zhong guo");
        Check(flag.Length == 1 && flag[0] == "🇨🇳", "Word-to-emoji suggestion");
        var direct = EmojiSuggester.Suggest(["ok"], "ok");
        Check(direct.Length == 2 && direct[0] == "👌" && direct[1] == "✅", "Direct pinyin-to-emoji suggestion");
        var qaq = EmojiSuggester.Suggest(["qaq"], "QAQ");
        Check(qaq.Length == 2 && qaq[0] == "🥺" && qaq[1] == "😭", "Case-insensitive pinyin emoji suggestion");

        var (injected, injectedIdx) = EmojiSuggester.Inject(["你好", "泥豪"], [0, 1], "ni hao", enabled: true);
        Check(injected.Length == 4 && injectedIdx.Length == 4 &&
              injected[0] == "你好" && injectedIdx[0] == 0 &&
              injected[1] == "👋" && injectedIdx[1] == -1 &&
              injected[2] == "😊" && injectedIdx[2] == -1 &&
              injected[3] == "泥豪" && injectedIdx[3] == 1, "Emoji injection preserves rank 0 and marks synthetic indices");

        var (disabled, disabledIdx) = EmojiSuggester.Inject(["你好", "泥豪"], [0, 1], "ni hao", enabled: false);
        Check(disabled.Length == 2 && disabledIdx.Length == 2 && disabled[0] == "你好", "Disabled emoji suggestion leaves candidates unchanged");

        var nineChoices = new[] { "哈哈", "二", "三", "四", "五", "六", "七", "八", "九" };
        var nineIndices = new[] { 0, 1, 2, 3, 4, 5, 6, 7, 8 };
        var (capped, cappedIdx) = EmojiSuggester.Inject(nineChoices, nineIndices, "ha ha", enabled: true);
        Check(capped.Length == 9 && cappedIdx.Length == 9 && capped[0] == "哈哈" && capped[1] == "😂" && cappedIdx[1] == -1,
              "Emoji injection caps page size at 9");
    }

    private static async Task CheckNativeCommand(RimeEngine engine, string path, bool direct)
    {
        const int editor = 0x7fffffe0, service = 0x7fffffe2;
        int pid = 0;
        using var server = new TsfIpcServer($"TypeFlow-Command-Test-{Guid.NewGuid():N}", () => editor,
            (hwnd, owner, sender) => hwnd == editor && sender == Volatile.Read(ref pid) &&
                (direct ? Win32Api.GetWindowThreadProcessId(owner, out var actual) != 0 && actual == sender
                        : owner == service), engine);
        server.ShowComposing += view => view.Pick(1);
        server.Start();
        var info = new System.Diagnostics.ProcessStartInfo(path, server.PipeName + (direct ? " window" : " event"))
            { UseShellExecute = false, RedirectStandardInput = true, CreateNoWindow = true };
        using var process = System.Diagnostics.Process.Start(info) ?? throw new Exception("Missing native client");
        Volatile.Write(ref pid, process.Id);
        process.StandardInput.WriteLine("1");
        process.StandardInput.Close();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        await process.WaitForExitAsync(timeout.Token);
        if (process.ExitCode != 0) throw new Exception($"Native command client failed: {path}");
    }

    private static async Task CheckIdleFocus(RimeEngine engine)
    {
        // Use a separate pipe and synthetic HWNDs. No real foreground text is read or changed.
        const int editor = 0x7fffffe0, service = 0x7fffffe2;
        var pid = Environment.ProcessId;
        int focused = editor;
        // The pipe client and server share this test process. Simulate an external editor.
        var diagnostics = new CompatibilityDiagnostics(() => (focused, (uint)pid), ownPid: uint.MaxValue);
        using var server = new TsfIpcServer($"TypeFlow-Focus-{Guid.NewGuid():N}", () => focused,
            (window, owner, sender) => window == editor && owner == service && sender == pid, engine, diagnostics);
        diagnostics.Start();
        server.Start();
        Task<JsonElement> Send(object message) => SendToPipe(server.PipeName, message);
        Task<JsonElement> Key(int key, int epoch, int seq, int hwnd = editor, int owner = service) =>
            Send(new { type = "local", hwnd, service = owner, epoch, seq, key });
        Task<JsonElement> Focus(bool active, int hwnd, int msgHwnd, int seq) =>
            Send(new { type = "focus", active, hwnd, msgHwnd, pid, seq });
        Task<JsonElement> Probe(int owner = service) => Send(new { type = "localMode", hwnd = editor, service = owner });

        if ((await Probe()).TryGetProperty("ok", out _) != engine.Ready ||
            (await Probe(service + 1)).TryGetProperty("ok", out _) || server.IsTsfActive)
            throw new Exception("Mode query returned the wrong engine state or claimed focus");
        await Send(new { type = "focus", active = true, hwnd = editor, msgHwnd = service, pid = pid + 1, seq = 1000 });
        if (server.IsTsfActive) throw new Exception("Foreign PID claimed TSF focus");
        if (diagnostics.Read().Snapshot is not { ModeQuery: true, Focus: false } query || query.EngineReady != engine.Ready)
            throw new Exception("Mode diagnostic must distinguish the query from a focus edge");
        await Focus(true, editor, service, 1);
        if (diagnostics.Read().Snapshot is not { Focus: true, ModePostFailed: true })
            throw new Exception("Synthetic HWND should fail mode posting and preserve the focus edge");
        if (engine.Ready && Environment.GetEnvironmentVariable("TYPEFLOW_TEST_IDLE") == "1")
            await Task.Delay(TimeSpan.FromSeconds(31));
        await Focus(false, 0, service + 2, 2);
        await Focus(false, 0, 0, 3);
        await Focus(true, editor + 2, service + 2, 4);
        await Focus(true, editor, service + 2, 4);
        if (!server.IsTsfActive || server.ActiveTsfMsgHwnd != service)
            throw new Exception("Unrelated focus notifications displaced the idle editor");
        if (engine.Ready && (await Key('n', 5, 6)).GetProperty("text").GetString() != "n")
            throw new Exception("First character lost after idle");

        await Focus(false, 0, service, 7);
        await Focus(true, editor, service, 6);
        await Key('i', 5, 8);
        await Key(-2, 9, 10);
        await Key('i', 11, 12, editor + 2);
        await Key('i', 13, 14, owner: service + 2);
        if (server.IsTsfActive) throw new Exception("Stale or foreign request reclaimed focus");

        var first = await Key('n', 15, 16);
        if (!diagnostics.Read().Snapshot.Recovered) throw new Exception("Missing recovery signal");
        if (!server.IsTsfActive || server.ActivePid != pid) throw new Exception("Lost focus was not recovered");
        if (engine.Ready)
        {
            if (first.GetProperty("text").GetString() != "n") throw new Exception("Recovery lost or duplicated first key");
            await Key('i', 15, 17);
            await Focus(false, 0, service + 2, 18);
            await Key('h', 15, 19);
            await Key('a', 15, 20);
            await Key('o', 15, 21);
            if ((await Key(' ', 15, 22)).GetProperty("commit").GetString() != "你好")
                throw new Exception("Unrelated deactivation interrupted the recovered composition");
        }
        focused = editor + 2;
        await Focus(true, focused, service + 2, 23);
        await Focus(false, 0, service, 24);
        if (server.ActiveFocusHwnd != focused || server.ActiveTsfMsgHwnd != service + 2)
            throw new Exception("Real foreground switch lost to a late deactivation");
        var modes = ConfigStore.Shared.Config.AppAsciiModes;
        var hadMode = modes.TryGetValue("", out bool previous);
        try
        {
            modes[""] = true; // The synthetic HWND has no process name.
            focused = editor;
            if ((await Probe()).TryGetProperty("ok", out _) != engine.Ready)
                throw new Exception("Explicit English mode ignored engine readiness");
            var english = await Key('n', 25, 26);
            if (server.ActiveFocusHwnd != editor || (engine.Ready
                ? english.GetProperty("text").GetString() != "n"
                : english.TryGetProperty("ok", out _)))
                throw new Exception("Recovery lost English input or blocked offline passthrough");
        }
        finally
        {
            if (hadMode) modes[""] = previous;
            else modes.Remove("");
        }
        if (engine.Ready)
        {
            await Focus(true, editor, service, 27);
            int shown = 0, hidden = 0;
            server.ShowComposing += _ => shown++;
            server.HideHud += () => hidden++;
            Task<JsonElement> Native(int key, int seq) =>
                Send(new { type = "local", hwnd = editor, service, epoch = 28, seq, key, candidateUI = true });
            await Native('s', 29);
            await Native('h', 30);
            var page = await Native('i', 31);
            if (shown != 0 || !page.GetProperty("candidateUI").GetBoolean() ||
                page.GetProperty("candidates").GetArrayLength() < 2 || page.GetProperty("selection").GetInt32() != 0)
                throw new Exception($"Native TSF list unavailable or HUD shown before host decision: {page}, shown={shown}");
            await Native(-11, 31);
            if (diagnostics.Read().Snapshot is not { Candidate: CompatibilitySignal.DesktopSuppressed, EngineResponse: true })
                throw new Exception("Missing native visibility or Rime response");
            if (shown != 0 || hidden != 1) throw new Exception("Game-owned candidate list leaked the desktop HUD");
            var selected = await Native(0xff53, 32);
            if (selected.GetProperty("selection").GetInt32() != 1) throw new Exception("Native selection not updated");
            await Native(-10, 31);
            if (diagnostics.Read().Snapshot.Candidate != CompatibilitySignal.Negotiating)
                throw new Exception("Stale callback changed the renderer");
            if (shown != 0) throw new Exception("Stale page reclaimed the HUD");
            await Native(-10, 32);
            if (diagnostics.Read().Snapshot.Candidate != CompatibilitySignal.DesktopRequested)
                throw new Exception("Missing desktop fallback request");
            if (shown != 1) throw new Exception("Desktop candidate fallback failed");
            var result = await Native('2', 33);
            if (result.GetProperty("commit").GetString() != selected.GetProperty("candidates")[1].GetString())
                throw new Exception("Game candidate does not match committed text");
            await Native(-10, 32);
            if (shown != 1) throw new Exception("Closed UI appeared again");
            Console.WriteLine("TSF game list, selection, visibility negotiation and stale page checks passed.");
            diagnostics.Start();

            // These synthetic HWNDs reject PostMessage, like a higher-integrity host.
            // Keep the same low DWORD across pages to catch accidental x86 truncation.
            const long epoch = (1L << 35) + 123;
            const long firstPage = epoch + 1, nextPage = firstPage + (1L << 32);
            ComposingView? desktop = null;
            server.ShowComposing += view => desktop = view;
            Task<JsonElement> Compose(int key, long seq) =>
                Send(new { type = "local", hwnd = editor, service, epoch, seq, key, candidateUI = true, commandV1 = true });
            Task<JsonElement> Take(long seq, int owner = service, long session = epoch) =>
                Send(new { type = "takeCommand", hwnd = editor, service = owner, epoch = session, seq });
            var initial = await Compose('s', firstPage);
            var id = initial.GetProperty("signal").GetString();
            if (!Guid.TryParseExact(id, "N", out _)) throw new Exception("Blocked notification did not allocate a wake event");
            using var wake = EventWaitHandle.OpenExisting(@"Local\TypeFlow.Cmd." + id);
            await Compose(-10, firstPage);
            var oldPage = desktop ?? throw new Exception("Missing first desktop page");
            oldPage.Pick(0);
            if (!wake.WaitOne(0)) throw new Exception("Click did not signal the owner");
            var next = await Compose('h', nextPage);
            await Compose(-10, nextPage);
            oldPage.Pick(0);
            if (wake.WaitOne(0) || (await Take(nextPage)).TryGetProperty("command", out _))
                throw new Exception("Old click escaped to the next page");
            desktop!.Pick(1);
            desktop.Pick(0);
            if ((await Take(firstPage)).TryGetProperty("command", out _) ||
                (await Take(nextPage, service + 1)).TryGetProperty("command", out _) ||
                (await Take(nextPage, session: epoch + 1)).TryGetProperty("command", out _))
                throw new Exception("Wrong page, service or epoch consumed the click");
            focused = editor + 2;
            if ((await Take(nextPage)).TryGetProperty("command", out _)) throw new Exception("Background click accepted");
            focused = editor;
            if ((await Take(nextPage)).GetProperty("command").GetInt32() != 1 || wake.WaitOne(0) ||
                (await Take(nextPage)).TryGetProperty("command", out _))
                throw new Exception("Click changed, replayed or remained signalled");
            if (!diagnostics.Read().Snapshot.FallbackCommand) throw new Exception("Wake fallback missing from diagnostics");
            var picked = await Compose(0x10001, nextPage + 1);
            if (picked.GetProperty("commit").GetString() != next.GetProperty("candidates")[1].GetString())
                throw new Exception("Cross-bitness pick committed the wrong item");
            await Compose('a', nextPage + 2);
            server.ResetAfterPointerDown(service);
            if ((await Take(nextPage + 2)).GetProperty("command").GetInt32() != -1)
                throw new Exception("Pointer reset did not reach the composing thread");
            await Compose(-1, nextPage + 3);
            Console.WriteLine("TSF high-bit command routing, wake fallback, focus, reset and replay checks passed.");
        }
        if (engine.Ready)
        {
            using var literals = new TsfIpcServer($"TypeFlow-Literal-{Guid.NewGuid():N}", () => editor,
                (window, owner, sender) => window == editor && owner == service && sender == pid, engine);
            ComposingView? view = null;
            literals.ShowComposing += current => view = current;
            literals.Start();
            int sequence = 1;
            int literalEpoch = 0;
            Task<JsonElement> TypeKey(int key) => SendToPipe(literals.PipeName,
                new { type = "local", hwnd = editor, service, epoch = literalEpoch, seq = sequence++, key });
            async Task CheckLiteral(string input, int finish, string expected)
            {
                literalEpoch = sequence++;
                string typed = "";
                foreach (var letter in input)
                {
                    view = null;
                    var reply = await TypeKey(letter == '\b' ? 0xff08 : letter);
                    typed = letter == '\b' ? typed[..^1] : typed + letter;
                    if (reply.GetProperty("commit").GetString() != "" || view?.Preedit.Replace(" ", "") != typed)
                        throw new Exception("A mixed-case key was committed early or lost");
                    if (typed.Any(char.IsAsciiLetterUpper) && (view.Items.FirstOrDefault() != typed ||
                        view.Items.Count(item => item == typed) != 1 || view.Highlight != 0))
                        throw new Exception("Missing or duplicate literal candidate for " + typed);
                }
                if ((await TypeKey(finish)).GetProperty("commit").GetString() != expected)
                    throw new Exception("Incorrect literal selection or cancellation");
            }
            await CheckLiteral("ABC", ' ', "ABC");
            await CheckLiteral("TypeFlow", '1', "TypeFlow");
            await CheckLiteral("niABC", 0xff0d, "niABC");
            await CheckLiteral("ABC", 0xff1b, "");
            await CheckLiteral("niA\bhao", ' ', "你好");

            var config = ConfigStore.Shared.Config;
            var hadEnglish = config.AppAsciiModes.TryGetValue("", out var oldEnglish);
            bool autoCap = config.EnglishAutoCapitalize, autoSpace = config.EnglishAutoSpace;
            try
            {
                config.AppAsciiModes[""] = true;
                config.EnglishAutoSpace = config.EnglishAutoCapitalize = true;
                literals.UpdateLocalMode();
                literalEpoch = sequence++;
                var initial = await SendToPipe(literals.PipeName, new { type = "local", hwnd = editor,
                    service, epoch = literalEpoch, seq = sequence++, key = (int)'h', sentenceStart = true });
                if (initial.GetProperty("text").GetString() != "H") throw new Exception("English first key lost");
                await TypeKey('e');
                if (view == null || !view.Items.Contains("Hello") || view.Items[1] != "he")
                    throw new Exception("Missing English completion or raw alternative");
                int pick = Array.IndexOf(view.Items, "Hello");
                var chosen = await TypeKey(0x10000 + pick);
                if (chosen.GetProperty("commit").GetString() != "Hello " || !chosen.GetProperty("autoSpace").GetBoolean())
                    throw new Exception("English click spacing");
                await TypeKey('a');
                await TypeKey('b');
                await TypeKey('c');
                if ((await TypeKey('1')).GetProperty("commit").GetString() != "abc1")
                    throw new Exception("English number was consumed as a candidate");
                config.EnglishAutoSpace = config.EnglishAutoCapitalize = false;
                await SendToPipe(literals.PipeName, new { type = "local", hwnd = editor,
                    service, epoch = literalEpoch, seq = sequence++, key = (int)'a', sentenceStart = true });
                if ((await TypeKey(0x10000)).GetProperty("commit").GetString() != "a")
                    throw new Exception("Disabled English formatting changed text");
            }
            finally
            {
                config.EnglishAutoCapitalize = autoCap;
                config.EnglishAutoSpace = autoSpace;
                if (hadEnglish) config.AppAsciiModes[""] = oldEnglish;
                else config.AppAsciiModes.Remove("");
                literals.UpdateLocalMode();
            }
            bool original = config.EnableNextWordPrediction;
            bool hidden = false;
            literals.HideHud += () => hidden = true;
            try
            {
                config.EnableNextWordPrediction = true;
                await CheckLiteral("nihao", ' ', "你好");
                if (view is not { IsPrediction: true } bar)
                    throw new Exception("Missing next-word bar for 你好");
                hidden = false;
                config.EnableNextWordPrediction = false;
                literals.UpdateLocalMode();
                if (!hidden) throw new Exception("Disabling predictions left the bar visible");
                const int pickFirstPrediction = 0x10030;
                if ((await TypeKey(pickFirstPrediction)).TryGetProperty("ok", out _))
                    throw new Exception("Disabled prediction accepted a stale digit");
                await CheckLiteral("nihao", '1', "你好");
                if (view?.IsPrediction == true) throw new Exception("Disabled prediction reappeared");
                config.EnableNextWordPrediction = true;
                await CheckLiteral("nihao", ' ', "你好");
                if (view is not { IsPrediction: true } next)
                    throw new Exception("Re-enabling predictions did not restore the bar");
                bar.ExpirePrediction!();
                if ((await TypeKey(pickFirstPrediction)).GetProperty("commit").GetString() != next.Items[0])
                    throw new Exception("Old timer dismissed a newer prediction");
                await CheckLiteral("nihao", ' ', "你好");
                view!.ExpirePrediction!();
                if ((await TypeKey(pickFirstPrediction)).TryGetProperty("ok", out _))
                    throw new Exception("Expired prediction accepted a stale digit");
            }
            finally { config.EnableNextWordPrediction = original; }
        }
        Console.WriteLine("TSF idle focus, first-key recovery and uninterrupted composition passed.");
    }

    private static async Task<JsonElement> SendToPipe(string name, object message)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        using var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(timeout.Token);
        await pipe.WriteAsync(JsonSerializer.SerializeToUtf8Bytes(message), timeout.Token);
        await pipe.WriteAsync(new byte[] { 10 }, timeout.Token);
        using var reader = new StreamReader(pipe);
        return JsonSerializer.Deserialize<JsonElement>(await reader.ReadLineAsync(timeout.Token) ?? "");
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
