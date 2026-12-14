using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

internal sealed class LearningSyncManager
{
    internal static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "TypeFlow");
    internal static readonly string UserDir = Path.Combine(Root, "rime", "user");
    internal static readonly LearningSyncManager Shared = new();
    private readonly SemaphoreSlim _sync = new(1);
    private readonly object gate = new();
    private readonly LearningQueue queue = new(Path.Combine(Root, "learning_queue.bin"));
    private readonly CancellationTokenSource _stop = new();
    private CancellationTokenSource uploads = new();
    private TypeFlowConfig? settings;
    private string destination = "";
    private string? cachedEntries;
    internal event Action? EntriesChanged;
    internal string? CachedEntries(TypeFlowConfig config)
    {
        lock (gate) return Destination(config) == destination ? cachedEntries : null;
    }

    internal static string? ReadEntries(string root, string host)
    {
        try
        {
            if (File.ReadAllText(Path.Combine(root, "learning_host")) != host) return null;
            return File.ReadAllText(Path.Combine(root, "lexicon_entries.json"));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { return null; }
    }
    private DateTime _retryAfter;
    private volatile LocalCandidateReranker? ranker;
    internal LocalCandidateReranker Ranker => ranker ??= new LocalCandidateReranker(
        Path.Combine(Root, "learning", Destination(ConfigStore.Shared.Config), "learning_cache.json"));
    internal static string Destination(TypeFlowConfig c) => Convert.ToHexString(SHA256.HashData(
        Encoding.UTF8.GetBytes(c.HostUrl.TrimEnd('/') + "\n" + c.AccessToken)));

    private static readonly object DeviceLock = new();
    internal static string DeviceId(TypeFlowConfig c, string? root = null)
    {
        var path = Path.Combine(root ?? Root, "learning", Destination(c), "device_id");
        lock (DeviceLock)
        {
            if (!File.Exists(path) || !Guid.TryParse(File.ReadAllText(path), out var id))
            {
                id = Guid.NewGuid();
                AtomicWrite(path, Encoding.ASCII.GetBytes(id.ToString("N")));
            }
            return $"windows-{id:N}";
        }
    }

    internal static IEnumerable<string> TextFields(JsonElement item) => item.EnumerateObject()
        .Where(p => p.Value.ValueKind == JsonValueKind.String &&
            p.Name is not ("type" or "event_id" or "app_category" or "edge" or "outcome" or "op"))
        .Select(p => p.Value.GetString()!);
    internal static void AppendBounded(List<JsonElement> queue, JsonElement item)
    {
        if (queue.Count == 200) queue.RemoveAt(0);
        queue.Add(item);
    }
    internal void Start()
    {
        SettingsChanged();
        ConfigStore.Shared.ConfigChanged += SettingsChanged;
        _ = RunAsync();
    }
    internal void Stop() => _stop.Cancel();

    private void SettingsChanged()
    {
        var c = ConfigStore.Shared.Config.Clone();
        bool redeploy = false, switched;
        lock (gate)
        {
            var host = Destination(c);
            switched = destination != host;
            var policyChanged = settings?.NoLearningApps != c.NoLearningApps || settings?.NoLearningTerms != c.NoLearningTerms;
            if (!switched && !policyChanged && settings?.EnableLearningUpload == c.EnableLearningUpload &&
                settings.EnableAiFeedback == c.EnableAiFeedback) return;
            uploads.Cancel();
            uploads.Dispose();
            uploads = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            if (switched)
            {
                var marker = Path.Combine(Root, "learning_host");
                cachedEntries = ReadEntries(Root, host);
                var firstRun = !File.Exists(marker);
                var cache = Path.Combine(Root, "learning", host, "learning_cache.json");
                var old = Path.Combine(Root, "learning_cache.json");
                if (firstRun && File.Exists(old) && !File.Exists(cache)) AtomicWrite(cache, File.ReadAllBytes(old));
                ranker = new LocalCandidateReranker(cache);
                // Rime uses one active user directory. Never deploy the last host's dictionary.
                if (!firstRun && File.ReadAllText(marker) != host)
                {
                    var template = Path.Combine(AppContext.BaseDirectory, "rime", "typeflow_user.dict.yaml");
                    UpdateDictionary("typeflow_user.dict.yaml", File.Exists(template) ? File.ReadAllText(template) : "");
                    UpdateDictionary("typeflow_typo.custom.yaml", "");
                    File.Delete(Path.Combine(Root, "lexicon_entries.json"));
                    redeploy = settings != null && c.EnableLocalRime;
                }
                AtomicWrite(marker, Encoding.UTF8.GetBytes(host));
                destination = host;
            }
            settings = c;
            if (switched || policyChanged) queue.Open(c, host);
            else queue.Filter(c);
            Ranker.Settle(queue.Ids, new HashSet<string>(), 0);
        }
        if (switched) EntriesChanged?.Invoke();
        if (redeploy) RimeEngine.Shared.Redeploy(whenIdle: false);
    }

    internal static void AtomicWrite(string path, byte[] bytes)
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

    // A confirmed prediction is a local pair only. It has no typed code or upload event.
    internal void RecordPrediction(ConfirmedWord word, TypeFlowConfig config, string process)
    {
        lock (gate)
        {
            var current = ConfigStore.Shared.Config;
            if (!config.EnableLearning || !current.EnableLearning || config.LearningRevision != current.LearningRevision ||
                Destination(config) != destination || !LearningPolicy.SameHost(config, current) ||
                !LearningPolicy.AllowsApp(current, process) ||
                !LearningPolicy.AllowsText(current, word.Previous, word.Word)) return;
            Ranker.Record("", word.Word, 1, word.Previous);
        }
    }

    internal void Record(object value, TypeFlowConfig config, string process, LocalPreference? preference = null)
    {
        lock (gate)
        {
            var current = ConfigStore.Shared.Config;
            if (config.LearningRevision != current.LearningRevision || Destination(config) != destination || !LearningPolicy.SameHost(config, current) ||
                !LearningPolicy.AllowsApp(current, process) || !LearningPolicy.AllowsApp(config, process)) return;
            var item = JsonSerializer.SerializeToElement(value);
            var fields = TextFields(item).ToArray();
            if (!LearningPolicy.AllowsText(config, fields) || !LearningPolicy.AllowsText(current, fields)) return;
            string? id = null;
            if (LearningPolicy.CanUpload(config, item) && LearningPolicy.CanUpload(current, item))
            {
                var full = queue.Full;
                id = queue.Enqueue(current, item, process);
                if (full) Ranker.Settle(queue.Ids, new HashSet<string>(), 0);
            }
            if (preference is { } p && config.EnableLearning && current.EnableLearning)
            {
                var cat = string.IsNullOrEmpty(p.Category) ? WindowsAppCategory.Classify(process) : p.Category;
                Ranker.Record(p.Code, p.Word, p.Rank, p.Previous, id, p.Top1, p.PrevContext, cat);
            }
        }
    }

    internal void RecordCommit(TypeFlowConfig config, string process, string code, string text, int rank,
        string previous = "", string top1 = "", string prevContext = "", string category = "")
    {
        var compact = LearningPolicy.Compact(code ?? "");
        text = (text ?? "").Trim();
        if (!LearningPolicy.ValidCode(compact) || text.Length == 0) return;
        var cleanRank = Math.Max(1, rank);
        var cleanPrev = (previous ?? "").Trim();
        var cleanTop1 = (top1 ?? "").Trim();
        var cleanPrevCtx = (prevContext ?? "").Trim();
        var cleanCat = string.IsNullOrWhiteSpace(category) ? WindowsAppCategory.Classify(process) : category.Trim().ToLowerInvariant();
        var ev = new
        {
            type = "commit",
            code = compact,
            text,
            rank = cleanRank,
            prev_text = cleanPrev,
            top1 = cleanTop1,
            prev_context = cleanPrevCtx,
            app_category = cleanCat,
            ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
        };
        Record(ev, config, process, new LocalPreference(compact, text, cleanRank, cleanPrev, cleanTop1, cleanPrevCtx, cleanCat));
    }

    internal void RecordMisselect(TypeFlowConfig config, string code, string wrongText, string rightText,
        int wrongRank, int rightRank, string prevText, string category, string process = "")
    {
        var compact = LearningPolicy.Compact(code ?? "");
        wrongText = (wrongText ?? "").Trim();
        rightText = (rightText ?? "").Trim();
        prevText = (prevText ?? "").Trim();
        category = (category ?? "").Trim().ToLowerInvariant();
        if (!LearningPolicy.ValidCode(compact) || wrongText.Length == 0 || rightText.Length == 0 || wrongText == rightText)
            return;

        lock (gate)
        {
            var current = ConfigStore.Shared.Config;
            if (config.LearningRevision != current.LearningRevision || Destination(config) != destination ||
                !LearningPolicy.SameHost(config, current)) return;
            if (!string.IsNullOrWhiteSpace(process) &&
                (!LearningPolicy.AllowsApp(current, process) || !LearningPolicy.AllowsApp(config, process))) return;
            if (!LearningPolicy.AllowsText(config, compact, wrongText, rightText, prevText) ||
                !LearningPolicy.AllowsText(current, compact, wrongText, rightText, prevText)) return;

            if (config.EnableLearning && current.EnableLearning)
                Ranker.RecordMisselect(compact, wrongText, rightText, Math.Max(1, wrongRank), prevText, category);

            var item = JsonSerializer.SerializeToElement(new
            {
                type = "misselect",
                code = compact,
                wrong_text = wrongText,
                right_text = rightText,
                wrong_rank = Math.Max(1, wrongRank),
                right_rank = Math.Max(1, rightRank),
                prev_text = prevText,
                app_category = category,
                ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            });
            if (LearningPolicy.CanUpload(config, item) && LearningPolicy.CanUpload(current, item))
            {
                var full = queue.Full;
                queue.Enqueue(current, item, string.IsNullOrWhiteSpace(process) ? "typeflow" : process);
                if (full) Ranker.Settle(queue.Ids, new HashSet<string>(), 0);
            }
        }
    }

    internal async Task<bool> ApplyControlAsync(TypeFlowConfig config, string op, string code, string text,
        string prevText = "", CancellationToken ct = default)
    {
        var normalizedOp = (op ?? "").Trim().ToLowerInvariant();
        var compactCode = LearningPolicy.Compact(code ?? "");
        var cleanText = (text ?? "").Trim();
        var cleanPrev = (prevText ?? "").Trim();

        switch (normalizedOp)
        {
            case "pin":
                Ranker.PinLocal(compactCode, cleanText);
                break;
            case "unpin":
                Ranker.UnpinLocal(compactCode);
                break;
            case "demote":
                Ranker.DemoteLocal(compactCode, cleanText);
                break;
            case "reset":
                Ranker.ResetLocal(compactCode, cleanText);
                break;
            case "block_context":
                Ranker.BlockContextLocal(cleanPrev, cleanText);
                break;
            case "block":
            case "delete":
                Ranker.BlockLocalTerm(cleanText);
                break;
            default:
                return false;
        }

        try
        {
            await HostClient.Shared.SendControlAsync(config, normalizedOp, compactCode, cleanText, cleanPrev, ct)
                .ConfigureAwait(false);
            return true;
        }
        catch (HostClientException)
        {
            // Blocked by local privacy gate — do not queue for upload.
            return false;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception)
        {
            // Host offline or unreachable: fall back to queuing an explicit event with unique event_id.
            lock (gate)
            {
                var current = ConfigStore.Shared.Config;
                if (Destination(config) != destination || !LearningPolicy.SameHost(config, current))
                    return false;
                var item = JsonSerializer.SerializeToElement(new
                {
                    type = "explicit",
                    op = normalizedOp,
                    code = compactCode,
                    text = cleanText,
                    prev_text = cleanPrev,
                    ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                });
                if (LearningPolicy.CanUpload(config, item) && LearningPolicy.CanUpload(current, item))
                {
                    var full = queue.Full;
                    queue.Enqueue(current, item, "typeflow");
                    if (full) Ranker.Settle(queue.Ids, new HashSet<string>(), 0);
                }
            }
            return false;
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
                        await SyncAsync(c, pull, automatic: true);
                        if (pull) nextPull = DateTime.UtcNow.AddMinutes(5);
                    }
                    catch (Exception) { _retryAfter = DateTime.UtcNow.AddMinutes(1); }
                }
                await Task.Delay(15000, _stop.Token);
            }
        }
        catch (OperationCanceledException) { }
    }

    internal async Task SyncAsync(TypeFlowConfig c, bool pull = true, bool automatic = false)
    {
        await _sync.WaitAsync(_stop.Token);
        try
        {
            var host = HostClient.Shared;
            JsonElement[] batch;
            CancellationToken token;
            long since;
            lock (gate)
            {
                if (Destination(c) != destination || !LearningPolicy.SameHost(c, ConfigStore.Shared.Config)) return;
                token = uploads.Token;
                batch = c.EnableLearningUpload && ConfigStore.Shared.Config.EnableLearningUpload &&
                    c.LearningRevision == ConfigStore.Shared.Config.LearningRevision ? queue.Batch : [];
                since = Ranker.Version;
            }
            if (batch.Length > 0)
            {
                var response = await host.SendEvents(c, batch, token);
                lock (gate)
                {
                    if (token.IsCancellationRequested || Destination(c) != destination) return;
                    var ack = queue.Acknowledge(batch, response);
                    Ranker.Settle(queue.Ids, ack.Ids, ack.Version);
                }
            }
            if (!pull || automatic && !ConfigStore.Shared.Config.EnableAutoLexiconSync) return;
            var entries = await host.Entries(c);
            // A legacy server does not advance its learning version for manual lexicon edits.
            var entriesPath = Path.Combine(Root, "lexicon_entries.json");
            if (!File.Exists(entriesPath) || File.ReadAllText(entriesPath) != entries) since = 0;
            var data = await host.Bundle(c, since);
            bool changed, entriesChanged;
            lock (gate)
            {
                if (token.IsCancellationRequested || Destination(c) != destination || !LearningPolicy.SameHost(c, ConfigStore.Shared.Config) ||
                    automatic && !ConfigStore.Shared.Config.EnableAutoLexiconSync) return;
                if (data.Length > 0)
                {
                    var bundle = JsonSerializer.Deserialize<JsonElement>(data);
                    if (!bundle.TryGetProperty("not_modified", out var same) || !same.GetBoolean())
                        Ranker.ApplyBundle(bundle);
                }
                // The bundle already contains the lexicon and filters blocked readings.
                // Appending a second export would duplicate weights and resurrect deleted terms.
                changed = UpdateDictionary("typeflow_user.dict.yaml", Ranker.LearnedYaml);
                changed |= UpdateDictionary("typeflow_typo.custom.yaml", Ranker.TypoYaml);
                AtomicWrite(entriesPath, Encoding.UTF8.GetBytes(entries));
                entriesChanged = cachedEntries != entries;
                cachedEntries = entries;
            }
            if (entriesChanged) EntriesChanged?.Invoke();
            if (changed && c.EnableLocalRime) RimeEngine.Shared.Redeploy(whenIdle: true);
        }
        finally { _sync.Release(); }
    }
}
