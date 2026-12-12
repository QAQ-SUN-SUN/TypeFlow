using TypeFlow.Core;

internal static class LearningCenterTests
{
    internal static void Run()
    {
        var hints = new SessionPreferences();
        hints.Record("code", "di zhi", "地址", "主机");
        if (hints.Complete("code", "主机", "di") != null) throw new Exception("Single event promoted");
        hints.Record("code", "dizhi", "地址", "主机");
        if (hints.Complete("code", "主机", "di")?.Word != "地址" ||
            hints.Complete("chat", "主机", "di") != null || hints.Complete("code", "主机", "d") != null ||
            hints.Complete("code", "主机", "dizhi") != null || hints.Boost("code", "dizhi", "地址") <= 1 ||
            hints.Boost("chat", "dizhi", "地址") != 0) throw new Exception("Context matching or scene isolation");
        hints.Record("code", "dizhi", "抵制", "主机");
        if (hints.Boost("code", "dizhi", "地址") != 0 || hints.Complete("code", "主机", "di") != null)
            throw new Exception("Correction did not invalidate the earlier hint");
        hints.Clear();
        if (Environment.GetEnvironmentVariable("TYPEFLOW_LEARNING_FIXTURES") is string directory)
        {
            string Sample(string name) => File.ReadAllText(Path.Combine(directory, name + ".json"));
            if (LearningItem.Parse(Sample("overview"), "items").Single(x => x.Kind == "word") is not { Text: "打", Count: 2, Score: 3 } ||
                LearningItem.Parse(Sample("overview"), "devices").Count() != 2 ||
                LearningItem.Parse(Sample("blocked"), "items").Single().ActionTitle != "解除屏蔽" ||
                LearningItem.Parse(Sample("entries"), "entries").Single().Code != "ci yu" ||
                LearningItem.Parse(Sample("memory"), "pinned").Single().Text != "词语")
                throw new Exception("Unexpected host learning records");
            Console.WriteLine("Verified host-generated learning, memory, device and deletion records.");
        }
        const string data = """
            {"items":[
              {"kind":"word","text":"打","code":"da","score":3.5,"count":4,"last_ts":1700000000},
              {"kind":"context","text":"打","previous":"准备","count":2,"score":2},
              {"kind":"blocked","text":"词","code":"ci","expires_at":1900000000}],
             "devices":[{"id":"device-a","last_ts":1700000000}],
             "entries":[{"id":"e","term":"词语","pinyin":"ci yu","weight":200}],
             "learned":[{"id":"m","wrong":"哈吉米","term":"哈基米","hits":2}],
             "pinned":[{"id":"p","term":"主机"}]}
            """;
        var items = LearningItem.Parse(data, "items").ToArray();
        if (items[0].Score != 3.5 || items[0].Count != 4 || items[0].ActionTitle != "屏蔽此编码" ||
            items[1].Detail != "准备 → 打" || items[1].ActionTitle != "屏蔽整词" ||
            items[2].ActionTitle != "解除屏蔽" || items[2].Date == "—" ||
            LearningItem.Parse(data, "devices").Single() is not { Text: "device-a", ActionTitle: "" } ||
            LearningItem.Parse(data, "entries").Single().Score != 200 ||
            LearningItem.Parse(data, "learned").Single() is not { Id: "m", Count: 2, Detail: "哈吉米 → 哈基米" } ||
            LearningItem.Parse(data, "pinned").Single().Label != "手动置顶")
            throw new Exception("Learning center display or operation scope mismatch");
        Exception? error = null;
        var sta = new Thread(() =>
        {
            try
            {
                // Instantiate the compiled WPF resources without showing a window or contacting a host.
                var window = new TypeFlow.UI.LearningCenterWindow();
                if (window.Category.Items.Count != 7) throw new Exception("Missing learning center categories");
                window.Close();
            }
            catch (Exception ex) { error = ex; }
        });
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        sta.Join();
        if (error != null) throw new Exception("Failed to load the learning center", error);
        Console.WriteLine("Learning center UI, records and action scopes passed.");
    }
}
