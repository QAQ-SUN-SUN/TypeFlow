using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

// The caller serializes queue changes with host switches and cache writes.
internal sealed class LearningQueue(string path)
{
    private readonly List<JsonElement> items = [];
    private byte[] entropy = [];
    internal bool Full => items.Count == 200;
    internal JsonElement[] Batch => items.ToArray();
    internal HashSet<string> Ids => items.Select(Id).ToHashSet();
    internal static string Id(JsonElement item) => item.GetProperty("event_id").GetString()!;

    internal void Open(TypeFlowConfig c, string host)
    {
        items.Clear();
        // Avoid retaining process names in events. A changed exclusion policy invalidates old batches.
        entropy = SHA256.HashData(Encoding.UTF8.GetBytes(host + "\n" + c.NoLearningApps + "\n" + c.NoLearningTerms));
        if (c.EnableLearningUpload && File.Exists(path))
        {
            try
            {
                var bytes = ProtectedData.Unprotect(File.ReadAllBytes(path), entropy, DataProtectionScope.CurrentUser);
                foreach (var item in JsonSerializer.Deserialize<JsonElement[]>(bytes) ?? [])
                    if (item.ValueKind == JsonValueKind.Object && item.TryGetProperty("event_id", out var id) &&
                        id.TryGetGuid(out _) && LearningPolicy.CanUpload(c, item))
                        LearningSyncManager.AppendBounded(items, item);
            }
            catch (Exception ex) when (ex is IOException or CryptographicException or JsonException or InvalidOperationException)
            {
                items.Clear();
            }
        }
        Persist();
    }

    internal void Filter(TypeFlowConfig c)
    {
        if (items.RemoveAll(item => !LearningPolicy.CanUpload(c, item)) > 0) Persist();
    }

    internal string? Enqueue(TypeFlowConfig c, object value, string process)
    {
        var node = JsonSerializer.SerializeToNode(value)!.AsObject();
        var id = Guid.NewGuid().ToString("D");
        node["event_id"] = id;
        node["app_category"] = WindowsAppCategory.Classify(process);
        var item = JsonSerializer.SerializeToElement(node);
        if (!LearningPolicy.AllowsApp(c, process) || !LearningPolicy.CanUpload(c, item)) return null;
        LearningSyncManager.AppendBounded(items, item);
        Persist();
        return id;
    }

    internal (HashSet<string> Ids, long Version) Acknowledge(JsonElement[] batch, string response)
    {
        var result = JsonSerializer.Deserialize<JsonElement>(response);
        var version = result.GetProperty("bundle_version").GetInt64();
        var ids = batch.Select(Id).ToHashSet();
        // Pre-ID hosts acknowledge a whole successful POST. An explicit [] acknowledges nothing.
        if (result.TryGetProperty("acked_ids", out var ack))
            ids.IntersectWith(ack.EnumerateArray().Select(x => x.GetString()!));
        items.RemoveAll(x => ids.Contains(Id(x)));
        Persist();
        return (ids, version);
    }

    private void Persist()
    {
        if (items.Count == 0) { File.Delete(path); return; }
        var data = ProtectedData.Protect(JsonSerializer.SerializeToUtf8Bytes(items), entropy, DataProtectionScope.CurrentUser);
        LearningSyncManager.AtomicWrite(path, data);
    }
}
