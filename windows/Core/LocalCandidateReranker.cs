using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TypeFlow.Core;

internal sealed class LocalCandidateReranker
{
    internal static LocalCandidateReranker Shared => LearningSyncManager.Shared.Ranker;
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

    internal long Version { get { lock (gate) return (long?)cache["version"] ?? 0; } }
    internal string TypoYaml { get { lock (gate) return (string?)cache["rime_typo_custom_yaml"] ?? ""; } }
    internal string LearnedYaml { get { lock (gate) return (string?)cache["rime_user_dict_yaml"] ?? ""; } }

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
                    // Local rows contain [word, total, pending deltas by UUID, acknowledged total, version].
                    if (field.StartsWith("local_") && scores.ContainsKey(id))
                    {
                        // Old caches lack event attribution. Keep the stronger weight on overlap.
                        if (entry.Count == 2)
                        {
                            value = Math.Max(0, value - scores[id]);
                            entry.Add(new JsonObject());
                            entry.Add(0d);
                            entry.Add(0L);
                        }
                        else if (entry.Count >= 5 && (long)entry[4]! <= Version)
                        {
                            value = Math.Max(0, value - (double)entry[3]!);
                            entry[3] = 0d;
                            entry[4] = 0L;
                        }
                        entry[1] = value;
                    }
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
            if ((long?)next["version"] is long version && version < Version) return;
            foreach (var field in new[] { "local_unigram_boost", "local_context_bigrams" })
                next[field] = cache[field]?.DeepClone();
            cache = next;
            Index();
            Save();
        }
    }
    // The server may omit a rare word or context for several snapshots. Keep its
    // confirmed delta until that specific row returns, even across restarts.
    internal void Settle(ISet<string> queued, ISet<string> acknowledged, long version)
    {
        lock (gate)
        {
            bool dirty = false;
            foreach (var field in new[] { "local_unigram_boost", "local_context_bigrams" })
            {
                if (cache[field] is not JsonObject table) continue;
                foreach (var rows in table.Select(x => x.Value).OfType<JsonArray>())
                foreach (var row in rows.OfType<JsonArray>())
                {
                    if (row.Count < 5 || row[2] is not JsonObject pending || pending.Count == 0) continue;
                    foreach (var (id, delta) in pending.ToArray())
                    {
                        if (queued.Contains(id)) continue;
                        if (acknowledged.Contains(id))
                        {
                            row[3] = (double)row[3]! + (double)delta!;
                            row[4] = Math.Max(version, (long)row[4]!);
                        }
                        pending.Remove(id);
                        dirty = true;
                    }
                }
            }
            if (dirty) Save();
        }
    }
    private static string Normalize(string code) => LearningPolicy.Compact(code.Trim());
    private static int Length(string text) => new StringInfo(text).LengthInTextElements;

    internal bool IsBlocked(string code, string word)
    {
        lock (gate) return IsDeleted("unigram_boost", Normalize(code), word);
    }
    internal int[] Rank(IReadOnlyList<string> words, string code, string previous,
        SessionPreferences? hints = null, string category = "")
    {
        code = Normalize(code);
        bool initials = code.Length >= 2 && code.All("bcdfghjklmnpqrstvwxyz".Contains);
        lock (gate)
        {
            return Enumerable.Range(0, words.Count).OrderByDescending(i =>
            {
                double u = scores.GetValueOrDefault(("unigram_boost", code, words[i]));
                double b = scores.GetValueOrDefault(("context_bigrams", previous, words[i]));
                double scene = hints == null || IsDeleted("unigram_boost", code, words[i])
                    ? 0 : hints.Boost(category, code, words[i]);
                double uBoost = u >= 1.2 ? Math.Min(12.0, u * 1.45 + 0.8) : (u >= 0.4 ? u * 0.8 : 0.0);
                double bBoost = b >= 0.8 ? Math.Min(8.0, b * 1.2) : 0.0;
                return words.Count - i + scene + uBoost + bBoost + (initials && Length(words[i]) == code.Length ? 2.5 : 0);
            }).ToArray();
        }
    }
    internal void Record(string code, string word, int rank, string previous, string? eventId = null)
    {
        if (word.Length == 0 || new[] { code, word, previous }.Any(LocalPrivacyGate.IsSensitive)) return;
        lock (gate)
        {
            void Add(string group, string key, double delta)
            {
                if (key.Length == 0 || IsDeleted(group, key, word)) return;
                var table = (JsonObject)(cache["local_" + group] ??= new JsonObject());
                var list = (JsonArray)(table[key] ??= new JsonArray());
                var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == word);
                if (row == null) { row = new JsonArray(word, 0.0); list.Add(row); }
                var old = (double)row[1]!;
                var next = Math.Min(30, old + delta);
                if (row.Count == 2)
                {
                    row.Add(new JsonObject());
                    row.Add(0d);
                    row.Add(0L);
                }
                if (eventId != null) row[2]![eventId] = next - old;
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
