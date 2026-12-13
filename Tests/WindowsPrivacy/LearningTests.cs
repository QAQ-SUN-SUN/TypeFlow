using System.Text.Json;
using TypeFlow.Core;

internal static class LearningTests
{
    private static void Check(bool result, string message)
    {
        if (!result) throw new Exception(message);
    }

    internal static void Run()
    {
        CheckLearningContent();
        var old = JsonSerializer.Deserialize<TypeFlowConfig>("""{"EnableLearning":true,"EnableAutoLexiconSync":true}""")!.Clone();
        Check(old.EnableLearning && old.EnableAutoLexiconSync && !old.EnableLearningUpload && !old.EnableAiFeedback, "Consent migration");
        var c = new TypeFlowConfig { EnableLearningUpload = true, NoLearningApps = "Chat,Code.EXE",
            NoLearningTerms = "主机，di zhi", ProtectedTerms = ["TypeFlow"] }.Clone();
        Check(!c.EnableLearning && !c.EnableAutoLexiconSync && !c.EnableAiFeedback, "Upload is independent");
        Check(!LearningPolicy.AllowsApp(c, "CODE") && !LearningPolicy.AllowsApp(c, "chat.exe") &&
              !LearningPolicy.AllowsApp(c, null) && LearningPolicy.AllowsApp(c, "notepad"), "Application exclusions");
        Check(!LearningPolicy.AllowsText(c, "主机地址") && !LearningPolicy.AllowsText(c, "di'zhi") &&
              LearningPolicy.AllowsText(c, "TypeFlow") && !LearningPolicy.AllowsText(c, "验 证", "13800138000"), "Term exclusions");
        foreach (var outcome in new[] { "accepted_first", "reverted", "switched", "" })
            Check(LearningPolicy.AiCorrection(outcome, 1, "ciyu", "次于", "词语") == null, "Passive AI fix");
        Check(LearningPolicy.AiCorrection("accepted_other", 0, "ciyu", "次于", "词语") == null &&
              LearningPolicy.AiCorrection("accepted_other", 1, "ciyu", "词语", "词语") == null, "Spurious AI switch");
        var fix = JsonSerializer.SerializeToElement(LearningPolicy.AiCorrection("accepted_other", 1, "ci yu", "次于", "词语"));
        Check(fix.GetProperty("outcome").GetString() == "accepted_other" && !LearningPolicy.CanUpload(c, fix), "AI fix requires feedback");
        c.EnableAiFeedback = true;
        Check(LearningPolicy.CanUpload(c, fix), "Consented AI fix");
        Check(CompositionLearning.DisplayRank(1, 5, 0) == 6 && CompositionLearning.DisplayRank(2, 7, 1) == 16, "Displayed global rank");
        var word = new ConfirmedWord("ci yu", "词语", 6, "新", null, "");
        Check(JsonSerializer.SerializeToElement(word.Signal()!.Event).GetProperty("rank").GetInt32() == 6, "Commit rank");
        foreach (var (edge, kept, code) in new[] { ("first", "词", "ci"), ("last", "语", "yu") })
        {
            var signal = (word with { Edge = edge, Original = "词语", Word = kept }).Signal()!;
            Check(JsonSerializer.SerializeToElement(signal.Event).GetProperty("edge").GetString() == edge &&
                signal.Preference.Code == code, "Trim edge");
        }
        Check((word with { Edge = "first", Original = "词语", Word = "语" }).Signal() == null, "Invalid prefix");
        Check(new ConfirmedWord("zhu ji di zhi", "主机地", 1, "", "first", "主机地址").Signal()?.Preference.Code == "zhujidi", "Remove suffix");

        var tracker = new CompositionLearning();
        tracker.Observe(0xff08, "zhu ji di zhu", 10);
        tracker.Observe(0xff08, "zhu ji di zh", 11);
        tracker.Observe('h', "zhu ji di z", 12);
        var signal1 = tracker.Finish("zhu ji di zhi", "主机地址", 13).Single();
        var typo = JsonSerializer.SerializeToElement(signal1.Event);
        Check(typo.GetProperty("abandoned_code").GetString() == "zhu" && typo.GetProperty("final_code").GetString() == "zhi" &&
            typo.GetProperty("final_text").GetString() == "址" && !typo.GetRawText().Contains("zhujidi"), "Extract changed syllable only");
        Check(tracker.Finish("zhu ji di zhi", "主机地址", 14).Length == 0, "No duplicate retype");
        tracker.Observe(0xff08, "ni ha o", 20);
        Check(tracker.Finish("ni hao", "你好", 21).Length == 0, "No change");
        tracker.Observe(0xff08, "nih ao", 22);
        tracker.Clear();
        Check(tracker.Finish("ni hap", "你好", 23).Length == 0, "Focus reset");
        tracker.Observe(0xff08, "ni hoa", 30);
        Check(tracker.Finish("ni hao", "你好", 31).Single().Preference.Code == "hoa", "Swap recovery");
        tracker.Observe(0xff08, "ni hoa", 40);
        Check(tracker.Finish("ni hao", "你好", 16000).Length == 0, "Expired draft");
        var temp = Directory.CreateTempSubdirectory("TypeFlow-learning-");
        try
        {
            var device = LearningSyncManager.DeviceId(c, temp.FullName);
            var other = c.Clone();
            other.AccessToken += "-another";
            const string entries = """{"entries":[{"term":"词语","pinyin":"ci yu"}]}""";
            var host = LearningSyncManager.Destination(c);
            File.WriteAllText(Path.Combine(temp.FullName, "lexicon_entries.json"), entries);
            Check(LearningSyncManager.ReadEntries(temp.FullName, host) == null, "Unattributed entries must stay hidden");
            File.WriteAllText(Path.Combine(temp.FullName, "learning_host"), host);
            Check(LearningSyncManager.ReadEntries(temp.FullName, host) == entries &&
                LearningSyncManager.ReadEntries(temp.FullName, LearningSyncManager.Destination(other)) == null,
                "Only the current host's personal lexicon may be shown offline");
            Check(device == LearningSyncManager.DeviceId(c.Clone(), temp.FullName) &&
                device != LearningSyncManager.DeviceId(other, temp.FullName) &&
                device != LearningSyncManager.DeviceId(c, Path.Combine(temp.FullName, "second")),
                "Device identity must be stable and scoped to installation and host credentials");
            QueueChecks(c, fix, temp.FullName);
            SnapshotChecks(Path.Combine(temp.FullName, "learning_cache.json"));
        }
        finally { temp.Delete(true); }
        Console.WriteLine("Learning consent, corrections, DPAPI retry, partial ACK and snapshot reconciliation passed.");
    }

    private static void CheckLearningContent()
    {
        var id = Guid.NewGuid().ToString("D");
        var item = JsonSerializer.SerializeToElement(new { type = "commit", code = "ciyu", text = "词语", event_id = id });
        using var content = HostClient.LearningContent(new { device_id = "windows-test", events = new[] { item } });
        // Query length before reading. Reading first would buffer streaming content
        // and hide the exact HTTP/1.1 regression this test protects against.
        var length = content.Headers.ContentLength;
        var bytes = content.ReadAsByteArrayAsync().GetAwaiter().GetResult();
        Check(length > 0 && length == bytes.Length && content.Headers.ContentType?.MediaType == "application/json",
            "Learning upload must advertise its JSON byte length before sending");
        using var doc = JsonDocument.Parse(bytes);
        var root = doc.RootElement;
        var received = root.GetProperty("events")[0];
        Check(root.GetProperty("device_id").GetString() == "windows-test" &&
            received.GetProperty("event_id").GetString() == id && received.GetProperty("text").GetString() == "词语",
            "Learning body must preserve Chinese text and retry identifiers");
    }

    private static void QueueChecks(TypeFlowConfig c, JsonElement fix, string root)
    {
        string path = Path.Combine(root, "queue.bin");
        string host = LearningSyncManager.Destination(c);
        var queue = new LearningQueue(path);
        queue.Open(c, host);
        var commit = new { type = "commit", code = "ciyu", text = "词语", rank = 2 };
        Check(queue.Enqueue(c, commit, "Code") == null, "Blocked app queued");
        var id = queue.Enqueue(c, commit, "notepad")!;
        var other = queue.Enqueue(c, fix, "notepad")!;
        Check(Guid.TryParse(id, out _) && Guid.TryParse(other, out _) && id != other &&
              !File.ReadAllText(path).Contains(id), "Unique protected event IDs");
        var retry = new LearningQueue(path);
        retry.Open(c, host);
        var batch = retry.Batch;
        Check(LearningQueue.Id(batch[0]) == id && batch[0].GetProperty("app_category").GetString() == "document" &&
            !batch[0].GetRawText().Contains("notepad") && !LearningSyncManager.TextFields(batch[0]).Contains(id), "Restart or metadata leak");
        retry.Acknowledge(batch, """{"bundle_version":3,"acked_ids":[]}""");
        Check(retry.Batch.Length == 2, "Empty ACK");
        retry.Acknowledge(batch, JsonSerializer.Serialize(new { bundle_version = 4, acked_ids = new[] { other } }));
        retry.Open(c, host);
        Check(retry.Batch.Length == 1 && LearningQueue.Id(retry.Batch[0]) == id, "Partial ACK after restart");
        retry.Acknowledge(retry.Batch, """{"bundle_version":5}""");
        Check(!File.Exists(path), "Legacy ACK");
        retry.Enqueue(c, commit, "notepad");
        c.EnableLearningUpload = false;
        retry.Filter(c);
        Check(!File.Exists(path) && retry.Batch.Length == 0, "Revoke upload");
        c.EnableLearningUpload = true;
        retry.Enqueue(c, commit, "notepad");
        c.AccessToken = "different";
        retry.Open(c, LearningSyncManager.Destination(c));
        Check(!File.Exists(path) && retry.Batch.Length == 0, "Host isolation");
    }

    private static void SnapshotChecks(string path)
    {
        var ranker = new LocalCandidateReranker(path);
        var hints = new SessionPreferences();
        for (int i = 0; i < 2; i++) hints.Record("chat", "da", "打", "");
        Check(ranker.Rank(["大", "打"], "da", "", hints, "chat")[0] == 1 &&
            ranker.Rank(["大", "打"], "da", "", hints, "code")[0] == 0, "Scene ranking");
        ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { version = 1, deleted_ids = new[] { "da\t打" } }));
        Check(ranker.Rank(["大", "打"], "da", "", hints, "chat")[0] == 0, "Blocked scene ranking");
        ranker.Record("ci", "词", 2, "新", "event1");
        ranker.Record("ci", "词", 2, "新", "event2");
        ranker.Settle(new HashSet<string>(), new HashSet<string> { "event1", "event2" }, 5);
        ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { version = 5 }));
        Check(ranker.Rank(["次", "词"], "ci", "")[0] == 1, "Omitted preference lost");
        ranker = new LocalCandidateReranker(path);
        var snapshot = JsonSerializer.SerializeToElement(new { version = 6,
            unigram_boost = new { ci = new object[][] { ["词", 3.0] }, xi = new object[][] { ["习", 1.5], ["弱", 0.5] } },
            context_bigrams = new Dictionary<string, object[][]> { ["新"] = [["词", 2.0]], ["学"] = [["习", 1.0]] } });
        ranker.ApplyBundle(snapshot);
        Check(ranker.Rank(["洗", "习"], "xi", "")[0] == 1 &&
            ranker.Rank(["洗", "系", "习"], "xi", "")[0] == 2 &&
            ranker.Rank(["若", "弱"], "xi", "")[0] == 0 &&
            ranker.Rank(["洗", "习"], "", "学")[0] == 1, "Gradient rerank boost curve");
        string[] uniCandidates = ["次", "此", "刺", "赐", "瓷", "辞", "词"];
        string[] biCandidates = ["次", "此", "刺", "词"];
        Check(ranker.Rank(uniCandidates, "ci", "")[0] == 0 &&
            ranker.Rank(biCandidates, "", "新")[0] == 0, "Snapshot double counted");
        ranker.Record("ci", "词", 2, "新");
        ranker.Record("ci", "词", 2, "新", "offline");
        ranker.ApplyBundle(snapshot);
        ranker.ApplyBundle(JsonSerializer.SerializeToElement(new { version = 4 }));
        Check(ranker.Version == 6 && ranker.Rank(uniCandidates, "ci", "")[0] == 6 &&
              ranker.Rank(biCandidates, "", "新")[0] == 3, "Local and offline weights were discarded");
    }
}
