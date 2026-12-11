using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TypeFlow.Core;

internal sealed class LearningSyncManager
{
    internal static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "TypeFlow");
    internal static readonly string UserDir = Path.Combine(Root, "rime", "user");
    internal static readonly LearningSyncManager Shared = new();
    private readonly SemaphoreSlim _sync = new(1);
    private readonly List<JsonElement> _queue = [];
    private readonly string _queueFile = Path.Combine(Root, "learning_queue.bin");
    private readonly CancellationTokenSource _stop = new();
    private string _destination = "";
    private DateTime _retryAfter;
    private static string Destination(TypeFlowConfig c) => Convert.ToHexString(SHA256.HashData(
        Encoding.UTF8.GetBytes(c.HostUrl.TrimEnd('/') + "\n" + c.AccessToken)));

    internal static IEnumerable<string> TextFields(JsonElement item) =>
        item.EnumerateObject().Where(p => p.Value.ValueKind == JsonValueKind.String).Select(p => p.Value.GetString()!);
    internal static void AppendBounded(List<JsonElement> queue, JsonElement item)
    {
        if (queue.Count == 200) queue.RemoveAt(0);
        queue.Add(item);
    }
    internal void Start()
    {
        var c = ConfigStore.Shared.Config;
        _destination = Destination(c);
        try
        {
            if (c.EnableLearning && File.Exists(_queueFile))
            {
                var bytes = ProtectedData.Unprotect(File.ReadAllBytes(_queueFile), Encoding.UTF8.GetBytes(_destination), DataProtectionScope.CurrentUser);
                foreach (var item in JsonSerializer.Deserialize<JsonElement[]>(bytes) ?? [])
                    if (!TextFields(item).Any(LocalPrivacyGate.IsSensitive)) AppendBounded(_queue, item);
            }
        }
        catch (Exception ex) when (ex is IOException or CryptographicException or JsonException) { _queue.Clear(); }
        SettingsChanged();
        ConfigStore.Shared.ConfigChanged += SettingsChanged;
        _ = RunAsync();
    }
    internal void Stop() => _stop.Cancel();
    private void SettingsChanged()
    {
        lock (_queue)
        {
            var c = ConfigStore.Shared.Config;
            if (!c.EnableLearning || Destination(c) != _destination)
            {
                _destination = Destination(c);
                _queue.Clear();
                Persist();
            }
        }
    }
    private void Persist()
    {
        if (_queue.Count == 0) { File.Delete(_queueFile); return; }
        var data = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(_queue),
            Encoding.UTF8.GetBytes(_destination), DataProtectionScope.CurrentUser);
        AtomicWrite(_queueFile, data);
    }
    private static void AtomicWrite(string path, byte[] bytes)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllBytes(path + ".tmp", bytes);
        File.Move(path + ".tmp", path, true);
    }

    private static bool UpdateDictionary(string name, string content)
    {
        var path = Path.Combine(UserDir, name);
        if (File.Exists(path) && File.ReadAllText(path) == content) return false;
        AtomicWrite(path, Encoding.UTF8.GetBytes(content));
        return true;
    }

    internal void Record(object value, TypeFlowConfig config)
    {
        var item = JsonSerializer.SerializeToElement(value);
        if (!config.EnableLearning || TextFields(item).Any(LocalPrivacyGate.IsSensitive) || LocalPrivacyGate.BlocksForeground()) return;
        lock (_queue)
        {
            if (!ConfigStore.Shared.Config.EnableLearning || Destination(config) != _destination) return;
            AppendBounded(_queue, item);
            Persist();
        }
    }

    private async Task RunAsync()
    {
        try
        {
            await Task.Delay(4000, _stop.Token);
            var nextPull = DateTime.MinValue;
            while (!_stop.IsCancellationRequested)
            {
                var c = ConfigStore.Shared.Config.Clone();
                var pull = c.EnableAutoLexiconSync && DateTime.UtcNow >= nextPull;
                if (DateTime.UtcNow >= _retryAfter)
                {
                    try
                    {
                        await SyncAsync(c, pull);
                        if (pull) nextPull = DateTime.UtcNow.AddMinutes(5);
                    }
                    catch (Exception) { _retryAfter = DateTime.UtcNow.AddMinutes(1); }
                }
                await Task.Delay(15000, _stop.Token);
            }
        }
        catch (OperationCanceledException) { }
    }

    internal async Task SyncAsync(TypeFlowConfig c, bool pull = true)
    {
        await _sync.WaitAsync(_stop.Token);
        try
        {
            var host = HostClient.Shared;
            JsonElement[] batch;
            lock (_queue) batch = c.EnableLearning && Destination(c) == _destination ? _queue.ToArray() : [];
            if (batch.Length > 0)
            {
                await host.SendEvents(c, batch);
                lock (_queue)
                {
                    _queue.RemoveAll(batch.Contains);
                    Persist();
                }
            }
            if (!pull) return;
            var entries = await host.Entries(c);
            var yaml = await host.Lexicon(c, rime: true);
            var bundle = JsonSerializer.Deserialize<JsonElement>(await host.Bundle(c, 0));
            var learned = bundle.GetProperty("rime_user_dict_yaml").GetString() ?? "";
            var lines = learned.Split('\n').SkipWhile(line => line.Trim() != "...").Skip(1);
            var merged = yaml.TrimEnd() + "\n" + string.Join("\n", lines.Where(line => line.Contains('\t'))) + "\n";
            bool changed = UpdateDictionary("typeflow_user.dict.yaml", merged);
            changed |= UpdateDictionary("typeflow_typo.custom.yaml", bundle.GetProperty("rime_typo_custom_yaml").GetString() ?? "");
            LocalCandidateReranker.Shared.ApplyBundle(bundle);
            if (changed && c.EnableLocalRime) RimeEngine.Shared.Redeploy(whenIdle: true);
            AtomicWrite(Path.Combine(Root, "lexicon_entries.json"), Encoding.UTF8.GetBytes(entries));
        }
        finally { _sync.Release(); }
    }
}
