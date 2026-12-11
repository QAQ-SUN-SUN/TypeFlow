using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TypeFlow.Core;

internal sealed class LocalCandidateReranker
{
    internal static readonly LocalCandidateReranker Shared = new(Path.Combine(LearningSyncManager.Root, "learning_cache.json"));
    private readonly object gate = new();
    private readonly string path;
    private JsonObject cache;
    private readonly Dictionary<(string, string, string), double> scores = [];
    private readonly HashSet<string> deleted = [];

    internal LocalCandidateReranker(string path)
    {
        this.path = path;
        try { cache = JsonNode.Parse(File.ReadAllBytes(path)) as JsonObject ?? new(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { cache = new(); }
        Index();
    }

    private void Index()
    {
        scores.Clear();
        deleted.Clear();
        if (cache["deleted_ids"] is JsonArray ids)
            foreach (var id in ids.OfType<JsonValue>())
                if (id.TryGetValue<string>(out var key)) deleted.Add(key);
        foreach (var group in new[] { "unigram_boost", "context_bigrams" })
        foreach (var field in new[] { group, "local_" + group })
        {
            if (cache[field] is not JsonObject table) continue;
            foreach (var (key, rows) in table)
            {
                if (rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue word || !word.TryGetValue<string>(out var text) ||
                        entry[1] is not JsonValue weight || !weight.TryGetValue<double>(out var value)) continue;
                    if (IsDeleted(group, key, text))
                    {
                        if (field.StartsWith("local_")) entries.Remove(entry);
                        continue;
                    }
                    var id = (group, key, text);
                    scores[id] = scores.GetValueOrDefault(id) + value;
                }
            }
        }
    }
    private bool IsDeleted(string group, string key, string text) =>
        deleted.Contains(text) || (group == "unigram_boost" && deleted.Contains(key + "\t" + text)) ||
        (group == "context_bigrams" && deleted.Any(id => id == key || id.EndsWith("\t" + text) || id.EndsWith("\t" + key)));

    private void Save()
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path + ".tmp", cache.ToJsonString());
        File.Move(path + ".tmp", path, true);
    }
    internal void ApplyBundle(JsonElement bundle)
    {
        lock (gate)
        {
            var next = JsonNode.Parse(bundle.GetRawText())!.AsObject();
            foreach (var field in new[] { "local_unigram_boost", "local_context_bigrams" })
                next[field] = cache[field]?.DeepClone();
            cache = next;
            Index();
            Save();
        }
    }
    private static string Normalize(string code) => code.Trim().ToLowerInvariant().Replace(" ", "").Replace("'", "");
    private static int Length(string text) => new StringInfo(text).LengthInTextElements;

    internal int[] Rank(IReadOnlyList<string> words, string code, string previous)
    {
        code = Normalize(code);
        bool initials = code.Length >= 2 && code.All("bcdfghjklmnpqrstvwxyz".Contains);
        lock (gate)
        {
            return Enumerable.Range(0, words.Count).OrderByDescending(i =>
            {
                double u = scores.GetValueOrDefault(("unigram_boost", code, words[i]));
                double b = scores.GetValueOrDefault(("context_bigrams", previous, words[i]));
                return words.Count - i + (u >= 2 ? Math.Min(6, .45 * u) : 0) +
                    (b >= 1.5 ? Math.Min(6, .55 * b) : 0) + (initials && Length(words[i]) == code.Length ? 2.5 : 0);
            }).ToArray();
        }
    }
    internal void Record(string code, string word, int rank, string previous)
    {
        if (word.Length == 0 || new[] { code, word, previous }.Any(LocalPrivacyGate.IsSensitive)) return;
        lock (gate)
        {
            void Add(string group, string key, double delta)
            {
                if (key.Length == 0 || IsDeleted(group, key, word)) return;
                var table = (JsonObject)(cache["local_" + group] ??= new JsonObject());
                var list = (JsonArray)(table[key] ??= new JsonArray());
                var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count == 2 && (string?)x[0] == word);
                if (row == null) { row = new JsonArray(word, 0.0); list.Add(row); }
                var old = (double)row[1]!;
                var next = Math.Min(30, old + delta);
                row[1] = next;
                var id = (group, key, word);
                scores[id] = scores.GetValueOrDefault(id) + next - old;
            }
            Add("unigram_boost", Normalize(code), rank > 1 ? 1.5 : .4);
            if (Length(previous) <= 6 && Length(word) <= 6) Add("context_bigrams", previous, 1);
            Save();
        }
    }
}
