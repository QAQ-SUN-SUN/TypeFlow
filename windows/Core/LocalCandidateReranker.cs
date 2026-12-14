using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TypeFlow.Core;

internal sealed class LocalCandidateReranker
{
    internal static LocalCandidateReranker Shared => LearningSyncManager.Shared.Ranker;
    private const long LocalDeleteTtlSeconds = 90L * 24 * 3600;
    private readonly object gate = new();
    private readonly string path;
    private JsonObject cache;
    private readonly Dictionary<(string, string, string), double> scores = [];
    private PersonalPinyinIndex pinyin = new();
    private readonly Dictionary<string, HashSet<string>> nextTerms = [];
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
        pinyin = new();
        nextTerms.Clear();
        deleted.Clear();
        if (cache["deleted_ids"] is JsonArray ids)
            foreach (var id in ids.OfType<JsonValue>())
                if (id.TryGetValue<string>(out var key)) deleted.Add(key);
        if (cache["local_deleted_ids"] is JsonObject localDeleted)
        {
            long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            foreach (var (term, node) in localDeleted.ToArray())
            {
                if (node is JsonValue v && v.TryGetValue<long>(out var ts) && now - ts < LocalDeleteTtlSeconds)
                    deleted.Add(term);
                else
                    localDeleted.Remove(term);
            }
        }
        foreach (var group in new[] { "unigram_boost", "context_bigrams" })
        foreach (var field in new[] { group, "local_" + group })
        {
            if (cache[field] is not JsonObject table) continue;
            foreach (var (rawKey, rows) in table)
            {
                var key = group == "unigram_boost" ? Normalize(rawKey) : rawKey;
                if (rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue word || !word.TryGetValue<string>(out var text) ||
                        entry[1] is not JsonValue weight || !weight.TryGetValue<double>(out var value)) continue;
                    if (IsDeleted(group, key, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(key))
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
        foreach (var ((group, key, text), val) in scores)
        {
            IndexScore(group, key, text, val);
        }
    }

    private void IndexScore(string group, string key, string word, double weight)
    {
        if (group == "unigram_boost") pinyin.Add(key, word, weight);
        else
        {
            if (!nextTerms.TryGetValue(key, out var terms)) nextTerms[key] = terms = [];
            terms.Add(word);
        }
    }

    internal static string? ExtractInitials(string code, string word)
    {
        if (string.IsNullOrWhiteSpace(code) || string.IsNullOrEmpty(word)) return null;
        var parts = PersonalPinyinIndex.Align(Normalize(code), word);
        return parts == null ? null : new string(parts.Select(p => p[0]).ToArray());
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
            foreach (var field in new[] { "local_unigram_boost", "local_context_bigrams", "local_deleted_ids" })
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

    internal void BlockLocalTerm(string word)
    {
        word = (word ?? "").Trim();
        if (word.Length == 0 || word.Length > 120 || LocalPrivacyGate.IsSensitive(word)) return;
        lock (gate)
        {
            var localDeleted = (JsonObject)(cache["local_deleted_ids"] ??= new JsonObject());
            localDeleted[word] = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (cache["local_unigram_boost"] is JsonObject localUni)
            {
                foreach (var (code, node) in localUni.ToArray())
                {
                    if (node is not JsonArray entries) continue;
                    foreach (var entry in entries.OfType<JsonArray>().ToArray())
                        if (entry.Count >= 1 && (string?)entry[0] == word) entries.Remove(entry);
                    if (entries.Count == 0) localUni.Remove(code);
                }
            }
            if (cache["local_context_bigrams"] is JsonObject localBi)
            {
                localBi.Remove(word);
                foreach (var (prev, node) in localBi.ToArray())
                {
                    if (node is not JsonArray entries) continue;
                    foreach (var entry in entries.OfType<JsonArray>().ToArray())
                        if (entry.Count >= 1 && (string?)entry[0] == word) entries.Remove(entry);
                    if (entries.Count == 0) localBi.Remove(prev);
                }
            }
            Index();
            Save();
        }
    }

    internal bool IsBlocked(string code, string word)
    {
        lock (gate) return IsDeleted("unigram_boost", Normalize(code), word);
    }

    internal string[] SuggestPersonalTerms(string code, int maxCount = 2, string previous = "",
        Func<string, bool>? allowed = null, int minLength = 1)
    {
        code = Normalize(code);
        if (code.Length == 0 || maxCount <= 0 || allowed?.Invoke(code) == false ||
            allowed?.Invoke(previous) == false) return [];
        lock (gate)
        {
            return pinyin.Candidates(code)
                .Where(word => word.Length >= minLength && !IsDeleted("unigram_boost", code, word) && allowed?.Invoke(word) != false)
                .Select(word => (Word: word, Weight: pinyin.Score(code, word, allowed),
                    Context: scores.GetValueOrDefault(("context_bigrams", previous, word))))
                .Where(x => x.Weight >= 0.4)
                .OrderByDescending(x => x.Context >= 0.8 ? x.Context : 0)
                .ThenByDescending(x => x.Weight)
                .ThenBy(x => x.Word, StringComparer.Ordinal)
                .Take(maxCount)
                .Select(x => x.Word)
                .ToArray();
        }
    }

    internal (string[] Choices, int[] Indices) RankPage(string[] items, string code, string previous,
        SessionPreferences? hints, string category, bool personalize, Func<string, bool> allowed, bool recall)
    {
        lock (gate)
        {
            var personal = recall && personalize && Normalize(code).Length >= 2
                ? SuggestPersonalTerms(code, 2, previous, allowed, minLength: 2) : [];
            string[] combined = [.. items, .. personal.Where(w => !items.Contains(w))];
            var order = Rank(combined, code, previous, hints, category, personalize, allowed, personal)
                .Where(i => !IsBlocked(code, combined[i])).Take(9).ToArray();
            return (order.Select(i => combined[i]).ToArray(), order.Select(i => i < items.Length ? i : -2).ToArray());
        }
    }

    internal string[] TopNextTerms(string previous, int maxCount = 5)
    {
        previous = (previous ?? "").Trim();
        if (previous.Length == 0 || maxCount <= 0) return [];
        lock (gate)
        {
            if (!nextTerms.TryGetValue(previous, out var terms)) return [];
            return terms.Select(word => (Word: word, Weight: scores[("context_bigrams", previous, word)]))
                .Where(x => x.Weight >= 0.8)
                .OrderByDescending(x => x.Weight)
                .ThenBy(x => x.Word, StringComparer.Ordinal)
                .Take(maxCount)
                .Select(x => x.Word)
                .ToArray();
        }
    }

    internal int[] Rank(IReadOnlyList<string> words, string code, string previous,
        SessionPreferences? hints = null, string category = "",
        bool personalize = true, Func<string, bool>? allowed = null, string[]? personal = null)
    {
        code = Normalize(code);
        bool initials = code.Length >= 2 && code.All("bcdfghjklmnpqrstvwxyz".Contains);
        lock (gate)
        {
            return Enumerable.Range(0, words.Count).OrderByDescending(i =>
            {
                // Score recalled and already visible personal terms from the same position.
                bool recalled = personal?.Contains(words[i]) == true;
                int position = recalled ? 0 : i;
                double baseline = words.Count - position + (initials && Length(words[i]) == code.Length ? 2.5 : 0);
                if (!personalize || IsDeleted("unigram_boost", code, words[i]) ||
                    allowed?.Invoke(words[i]) == false) return (0d, baseline);
                double u = pinyin.Score(code, words[i], allowed);
                double b = scores.GetValueOrDefault(("context_bigrams", previous, words[i]));
                double scene = hints?.Boost(category, code, words[i]) ?? 0;
                double uBoost = u >= 1.2 ? Math.Min(12.0, u * 1.45 + 0.8) : (u >= 0.4 ? u * 0.8 : 0.0);
                double bBoost = b >= 0.8 ? Math.Min(8.0, b * 1.2) : 0.0;
                return (recalled && b >= 0.8 ? b : 0d, baseline + scene + uBoost + bBoost);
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
                var updated = scores.GetValueOrDefault(id) + next - old;
                scores[id] = updated;
                IndexScore(group, key, word, updated);
            }
            Add("unigram_boost", Normalize(code), rank > 1 ? 1.5 : .4);
            if (Length(previous) <= 6 && Length(word) <= 6) Add("context_bigrams", previous, 1);
            Save();
        }
    }
}
