using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace TypeFlow.Core;

internal sealed class LocalCandidateReranker
{
    internal static LocalCandidateReranker Shared => LearningSyncManager.Shared.Ranker;

    private const long LocalDeleteTtlSeconds = 90L * 24 * 3600;
    private const double LongTermHalfLifeSeconds = 30.0 * 86400.0;
    private const double ShortTermHalfLifeSeconds = 86400.0;
    private const double DemoteHalfLifeSeconds = 14.0 * 86400.0;

    private static readonly string[] LocalFields =
    [
        "local_unigram_boost", "local_context_bigrams", "local_deleted_ids",
        "local_pinned_unigrams", "local_pin_times",
        "local_speculative_unigrams", "local_speculative_times",
        "local_demoted_unigrams", "local_demotion_times",
        "local_short_term_unigrams", "local_short_term_times",
        "local_context_ngrams", "local_context_ngram_times",
        "local_scene_unigrams", "local_scene_times",
        "local_mixed_terms", "local_reset_stamps",
        "local_unigram_times", "local_bigram_times",
    ];

    private readonly object gate = new();
    private readonly string path;
    private JsonObject cache;
    private double lastIndexedAt;

    private readonly Dictionary<(string, string, string), double> scores = [];
    private PersonalPinyinIndex pinyin = new();
    private readonly Dictionary<string, HashSet<string>> nextTerms = [];
    private readonly HashSet<string> deleted = new(StringComparer.Ordinal);
    private readonly HashSet<string> blockedContexts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> resetStamps = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> pinnedUnigrams = new(StringComparer.Ordinal);
    private readonly Dictionary<string, HashSet<string>> speculativeUnigrams = new(StringComparer.Ordinal);
    private readonly Dictionary<(string Code, string Text), double> demotedPenalties = [];
    private readonly Dictionary<(string Code, string Text), double> shortTermScores = [];
    private readonly Dictionary<(string Context, string Text), double> contextNgramScores = [];
    private readonly Dictionary<string, HashSet<string>> ngramNextTerms = new(StringComparer.Ordinal);
    private readonly Dictionary<(string Category, string Code, string Text), double> sceneScores = [];
    private readonly Dictionary<(string Code, string Text), double> mixedScores = [];
    private readonly HashSet<(string Code, string Text)> confirmedUnigrams = [];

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

    private static double NowSeconds(double? nowSeconds = null) =>
        nowSeconds ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;

    private static double Decay(double score, double lastTs, double now, double halfLife)
    {
        if (score <= 0) return 0;
        if (lastTs <= 0 || now <= lastTs) return score;
        return score * Math.Pow(0.5, (now - lastTs) / halfLife);
    }

    private static bool TryReadDouble(JsonNode? node, out double value)
    {
        value = 0;
        if (node is not JsonValue v) return false;
        if (v.TryGetValue<double>(out value)) return !double.IsNaN(value) && !double.IsInfinity(value);
        if (v.TryGetValue<long>(out var l)) { value = l; return true; }
        if (v.TryGetValue<int>(out var i)) { value = i; return true; }
        return false;
    }

    private static bool TryReadLong(JsonNode? node, out long value)
    {
        value = 0;
        if (node is not JsonValue v) return false;
        if (v.TryGetValue<long>(out value)) return true;
        if (v.TryGetValue<int>(out var i)) { value = i; return true; }
        if (v.TryGetValue<double>(out var d) && !double.IsNaN(d) && !double.IsInfinity(d))
        {
            value = (long)d;
            return true;
        }
        return false;
    }

    private static double ReadTimestamp(JsonObject? map, string key) =>
        map != null && TryReadDouble(map[key], out var ts) ? ts : 0;

    private void WriteTimestamp(string field, string key, double ts) =>
        ((JsonObject)(cache[field] ??= new JsonObject()))[key] = ts;

    private void RemoveTimestamp(string field, string key) =>
        (cache[field] as JsonObject)?.Remove(key);

    private static bool IsHan(char ch) => ch is >= '\u4E00' and <= '\u9FFF';

    private static string TrailingHan(string? raw, int maxLen = 12)
    {
        if (string.IsNullOrEmpty(raw)) return "";
        int end = raw.Length;
        int start = end;
        while (start > 0 && end - start < maxLen && IsHan(raw[start - 1])) start--;
        return start < end ? raw[start..end] : "";
    }

    private static bool IsValidHanContext(string? text) =>
        !string.IsNullOrEmpty(text) && text.Length is >= 2 and <= 12 && text.All(IsHan);

    private long EffectiveResetStamp(params string[] keys)
    {
        long max = 0;
        foreach (var k in keys)
        {
            if (string.IsNullOrEmpty(k)) continue;
            if (resetStamps.TryGetValue(k, out var ts) && ts > max) max = ts;
        }
        return max;
    }

    private bool IsStale(double localTs, params string[] keys)
    {
        var stamp = EffectiveResetStamp(keys);
        return stamp > 0 && localTs <= stamp;
    }

    private void RegisterDeletedKey(string key, long deletedAt = 0)
    {
        if (string.IsNullOrEmpty(key)) return;
        deleted.Add(key);
        if (key.StartsWith("ctx\t", StringComparison.Ordinal))
            blockedContexts.Add(key[4..]);
        if (deletedAt > 0)
            resetStamps[key] = Math.Max(resetStamps.GetValueOrDefault(key), deletedAt);
    }

    private void Index(double? nowSeconds = null)
    {
        double now = NowSeconds(nowSeconds);
        long nowSec = (long)now;
        lastIndexedAt = now;

        scores.Clear();
        pinyin = new();
        nextTerms.Clear();
        deleted.Clear();
        blockedContexts.Clear();
        resetStamps.Clear();
        pinnedUnigrams.Clear();
        speculativeUnigrams.Clear();
        demotedPenalties.Clear();
        shortTermScores.Clear();
        contextNgramScores.Clear();
        ngramNextTerms.Clear();
        sceneScores.Clear();
        mixedScores.Clear();
        confirmedUnigrams.Clear();

        // 1. Deleted IDs, tombstones (including ctx\tprev\ttext), and local_deleted_ids
        if (cache["deleted_ids"] is JsonArray ids)
            foreach (var id in ids.OfType<JsonValue>())
                if (id.TryGetValue<string>(out var key)) RegisterDeletedKey(key);

        if (cache["tombstones"] is JsonArray tombstones)
        {
            foreach (var item in tombstones.OfType<JsonObject>())
            {
                if (item["id"] is JsonValue idVal && idVal.TryGetValue<string>(out var key))
                {
                    TryReadLong(item["deleted_at"], out var delAt);
                    RegisterDeletedKey(key, delAt);
                }
            }
        }

        if (cache["local_deleted_ids"] is JsonObject localDeleted)
        {
            foreach (var (term, node) in localDeleted.ToArray())
            {
                if (TryReadLong(node, out var ts) && nowSec - ts < LocalDeleteTtlSeconds)
                    RegisterDeletedKey(term, ts);
                else
                    localDeleted.Remove(term);
            }
        }

        // 2. Watermark reset_stamps (synced + local)
        var syncedResetStamps = new Dictionary<string, long>(StringComparer.Ordinal);
        if (cache["reset_stamps"] is JsonObject syncedStamps)
        {
            foreach (var (k, v) in syncedStamps)
            {
                if (TryReadLong(v, out var ts) && ts > 0)
                {
                    syncedResetStamps[k] = ts;
                    resetStamps[k] = Math.Max(resetStamps.GetValueOrDefault(k), ts);
                }
            }
        }
        var localResetStamps = new Dictionary<string, long>(StringComparer.Ordinal);
        if (cache["local_reset_stamps"] is JsonObject localStamps)
        {
            foreach (var (k, v) in localStamps.ToArray())
            {
                if (TryReadLong(v, out var ts) && ts > 0 && nowSec - ts < LocalDeleteTtlSeconds)
                {
                    localResetStamps[k] = ts;
                    resetStamps[k] = Math.Max(resetStamps.GetValueOrDefault(k), ts);
                }
                else
                {
                    localStamps.Remove(k);
                }
            }
        }

        // 3. Speculative unigrams (synced + local)
        var syncedSpeculative = new HashSet<(string, string)>();
        if (cache["speculative_unigrams"] is JsonObject specSynced)
        {
            foreach (var (rawCode, node) in specSynced)
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || node is not JsonArray arr) continue;
                foreach (var item in arr.OfType<JsonValue>())
                {
                    if (!item.TryGetValue<string>(out var text) || string.IsNullOrEmpty(text)) continue;
                    if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                        continue;
                    syncedSpeculative.Add((code, text));
                    if (!speculativeUnigrams.TryGetValue(code, out var set))
                        speculativeUnigrams[code] = set = new HashSet<string>(StringComparer.Ordinal);
                    set.Add(text);
                }
            }
        }

        var localSpecTimes = cache["local_speculative_times"] as JsonObject;
        if (cache["local_speculative_unigrams"] is JsonObject specLocal)
        {
            foreach (var (rawCode, node) in specLocal.ToArray())
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || node is not JsonArray arr) { specLocal.Remove(rawCode); continue; }
                foreach (var item in arr.OfType<JsonValue>().ToArray())
                {
                    if (!item.TryGetValue<string>(out var text) || string.IsNullOrEmpty(text)) { arr.Remove(item); continue; }
                    var key = code + "\t" + text;
                    var ts = ReadTimestamp(localSpecTimes, key);
                    if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) ||
                        LocalPrivacyGate.IsSensitive(code) || IsStale(ts, key, text))
                    {
                        arr.Remove(item);
                        localSpecTimes?.Remove(key);
                        continue;
                    }
                    if (!speculativeUnigrams.TryGetValue(code, out var set))
                        speculativeUnigrams[code] = set = new HashSet<string>(StringComparer.Ordinal);
                    set.Add(text);
                }
                if (arr.Count == 0) specLocal.Remove(rawCode);
            }
        }

        // 4. Unigram boost & context bigrams (synced + local with settlement, watermark & 30d decay)
        var localUniTimes = cache["local_unigram_times"] as JsonObject;
        var localBiTimes = cache["local_bigram_times"] as JsonObject;
        var settledUnigrams = new Dictionary<(string, string), double>();

        foreach (var group in new[] { "unigram_boost", "context_bigrams" })
        foreach (var field in new[] { group, "local_" + group })
        {
            if (cache[field] is not JsonObject table) continue;
            bool isLocal = field.StartsWith("local_", StringComparison.Ordinal);
            foreach (var (rawKey, rows) in table.ToArray())
            {
                var key = group == "unigram_boost" ? Normalize(rawKey) : rawKey;
                if (rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue word || !word.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var value)) continue;

                    bool ctxBlocked = group == "context_bigrams" && IsContextBlockedLocked(key, text);
                    if (IsDeleted(group, key, text) || ctxBlocked || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(key))
                    {
                        if (isLocal)
                        {
                            entries.Remove(entry);
                            (group == "unigram_boost" ? localUniTimes : localBiTimes)?.Remove(key + "\t" + text);
                        }
                        continue;
                    }

                    var id = (group, key, text);
                    double localTs = 0;
                    if (isLocal)
                    {
                        var tsKey = key + "\t" + text;
                        localTs = ReadTimestamp(group == "unigram_boost" ? localUniTimes : localBiTimes, tsKey);
                        bool stale = group == "unigram_boost"
                            ? IsStale(localTs, tsKey, text)
                            : IsStale(localTs, "ctx\t" + tsKey, key, text);
                        if (stale)
                        {
                            entries.Remove(entry);
                            (group == "unigram_boost" ? localUniTimes : localBiTimes)?.Remove(tsKey);
                            continue;
                        }
                    }

                    // Local rows contain [word, total, pending deltas by UUID, acknowledged total, version].
                    if (isLocal && scores.ContainsKey(id))
                    {
                        // Old caches lack event attribution. Keep the stronger weight on overlap.
                        if (entry.Count == 2)
                        {
                            value = Math.Max(0, value - scores[id]);
                            entry.Add(new JsonObject());
                            entry.Add(0d);
                            entry.Add(0L);
                        }
                        else if (entry.Count >= 5 && TryReadLong(entry[4], out var ackVer) && ackVer <= Version &&
                            TryReadDouble(entry[3], out var ackVal))
                        {
                            value = Math.Max(0, value - ackVal);
                            entry[3] = 0d;
                            entry[4] = 0L;
                            if (group == "unigram_boost" && value <= 0)
                                settledUnigrams[(key, text)] = localTs;
                        }
                        entry[1] = value;
                    }

                    double effective = isLocal ? Decay(value, localTs, now, LongTermHalfLifeSeconds) : value;
                    if (effective > 0)
                    {
                        scores[id] = scores.GetValueOrDefault(id) + effective;
                        if (group == "unigram_boost" && (isLocal || !syncedSpeculative.Contains((key, text))))
                            confirmedUnigrams.Add((key, text));
                    }
                }
                if (isLocal && entries.Count == 0) table.Remove(rawKey);
            }
        }

        foreach (var ((group, key, text), val) in scores)
            IndexScore(group, key, text, val);

        // 5. Short-term unigrams (24h half-life)
        if (cache["short_term_unigrams"] is JsonObject syncedShort)
        {
            foreach (var (rawCode, rows) in syncedShort)
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val) || val <= 0) continue;
                    if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                        continue;
                    shortTermScores[(code, text)] = Math.Min(6.0, Math.Max(shortTermScores.GetValueOrDefault((code, text)), val));
                }
            }
        }

        var localShortTimes = cache["local_short_term_times"] as JsonObject;
        if (cache["local_short_term_unigrams"] is JsonObject localShort)
        {
            foreach (var (rawCode, rows) in localShort.ToArray())
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) { localShort.Remove(rawCode); continue; }
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val)) { entries.Remove(entry); continue; }
                    var tsKey = code + "\t" + text;
                    var ts = ReadTimestamp(localShortTimes, tsKey);
                    bool settledAway = settledUnigrams.TryGetValue((code, text), out var settledTs) && ts <= settledTs;
                    double decayed = Decay(val, ts, now, ShortTermHalfLifeSeconds);
                    if (settledAway || decayed < 0.05 || IsDeleted("unigram_boost", code, text) ||
                        LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code) ||
                        IsStale(ts, tsKey, text))
                    {
                        entries.Remove(entry);
                        localShortTimes?.Remove(tsKey);
                        continue;
                    }
                    shortTermScores[(code, text)] = Math.Min(6.0, shortTermScores.GetValueOrDefault((code, text)) + decayed);
                }
                if (entries.Count == 0) localShort.Remove(rawCode);
            }
        }

        // 6. Demoted unigrams (14d half-life)
        if (cache["demoted_unigrams"] is JsonObject syncedDemoted)
        {
            foreach (var (rawCode, rows) in syncedDemoted)
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var pen) || pen <= 0) continue;
                    if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                        continue;
                    demotedPenalties[(code, text)] = Math.Min(5.0, Math.Max(demotedPenalties.GetValueOrDefault((code, text)), pen));
                }
            }
        }

        var localDemoteTimes = cache["local_demotion_times"] as JsonObject;
        if (cache["local_demoted_unigrams"] is JsonObject localDemoted)
        {
            foreach (var (rawCode, rows) in localDemoted.ToArray())
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) { localDemoted.Remove(rawCode); continue; }
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var pen)) { entries.Remove(entry); continue; }
                    var tsKey = code + "\t" + text;
                    var ts = ReadTimestamp(localDemoteTimes, tsKey);
                    double decayed = Decay(pen, ts, now, DemoteHalfLifeSeconds);
                    if (decayed < 0.05 || IsDeleted("unigram_boost", code, text) ||
                        LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code) ||
                        IsStale(ts, tsKey, text))
                    {
                        entries.Remove(entry);
                        localDemoteTimes?.Remove(tsKey);
                        continue;
                    }
                    demotedPenalties[(code, text)] = Math.Min(5.0, Math.Max(demotedPenalties.GetValueOrDefault((code, text)), decayed));
                }
                if (entries.Count == 0) localDemoted.Remove(rawCode);
            }
        }

        // 7. Pinned unigrams (local pin wins if newer than synced pin\tcode reset stamp; else synced pin)
        TryReadLong(cache["updated_at"], out var syncedUpdatedAt);
        if (cache["pinned_unigrams"] is JsonObject syncedPins)
        {
            foreach (var (rawCode, node) in syncedPins)
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || node is not JsonValue v || !v.TryGetValue<string>(out var text) || string.IsNullOrEmpty(text))
                    continue;
                if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                    continue;
                if (localResetStamps.TryGetValue("pin\t" + code, out var localUnpinTs) && localUnpinTs > syncedUpdatedAt)
                    continue;
                pinnedUnigrams[code] = text;
            }
        }

        var localPinTimes = cache["local_pin_times"] as JsonObject;
        if (cache["local_pinned_unigrams"] is JsonObject localPins)
        {
            foreach (var (rawCode, node) in localPins.ToArray())
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || node is not JsonValue v || !v.TryGetValue<string>(out var text) || string.IsNullOrEmpty(text))
                {
                    localPins.Remove(rawCode);
                    continue;
                }
                var pinTs = ReadTimestamp(localPinTimes, code);
                var syncedPinReset = syncedResetStamps.GetValueOrDefault("pin\t" + code);
                var keyReset = EffectiveResetStamp(code + "\t" + text, text);
                if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) ||
                    LocalPrivacyGate.IsSensitive(code) ||
                    (syncedPinReset > 0 && pinTs <= syncedPinReset) ||
                    (keyReset > 0 && pinTs <= keyReset))
                {
                    localPins.Remove(rawCode);
                    localPinTimes?.Remove(code);
                    continue;
                }
                pinnedUnigrams[code] = text;
            }
        }

        foreach (var (pcode, ptext) in pinnedUnigrams)
        {
            demotedPenalties.Remove((pcode, ptext));
            confirmedUnigrams.Add((pcode, ptext));
            if (speculativeUnigrams.TryGetValue(pcode, out var sset))
                sset.Remove(ptext);
        }

        // 8. Multi-word context n-grams (2..12 CJK chars)
        if (cache["context_ngrams"] is JsonObject syncedNgrams)
        {
            foreach (var (ctx, rows) in syncedNgrams)
            {
                if (string.IsNullOrEmpty(ctx) || rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val) || val <= 0) continue;
                    if (IsDeleted("context_bigrams", ctx, text) || IsContextBlockedLocked(ctx, text) ||
                        LocalPrivacyGate.IsSensitive(ctx) || LocalPrivacyGate.IsSensitive(text))
                        continue;
                    contextNgramScores[(ctx, text)] = contextNgramScores.GetValueOrDefault((ctx, text)) + val;
                    if (!ngramNextTerms.TryGetValue(ctx, out var set))
                        ngramNextTerms[ctx] = set = new HashSet<string>(StringComparer.Ordinal);
                    set.Add(text);
                }
            }
        }

        var localNgramTimes = cache["local_context_ngram_times"] as JsonObject;
        if (cache["local_context_ngrams"] is JsonObject localNgrams)
        {
            foreach (var (ctx, rows) in localNgrams.ToArray())
            {
                if (string.IsNullOrEmpty(ctx) || rows is not JsonArray entries) { localNgrams.Remove(ctx); continue; }
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val)) { entries.Remove(entry); continue; }
                    var tsKey = ctx + "\t" + text;
                    var ts = ReadTimestamp(localNgramTimes, tsKey);
                    double decayed = Decay(val, ts, now, LongTermHalfLifeSeconds);
                    if (decayed < 0.05 || IsDeleted("context_bigrams", ctx, text) || IsContextBlockedLocked(ctx, text) ||
                        LocalPrivacyGate.IsSensitive(ctx) || LocalPrivacyGate.IsSensitive(text) ||
                        IsStale(ts, "ctx\t" + tsKey, ctx, text))
                    {
                        entries.Remove(entry);
                        localNgramTimes?.Remove(tsKey);
                        continue;
                    }
                    contextNgramScores[(ctx, text)] = contextNgramScores.GetValueOrDefault((ctx, text)) + decayed;
                    if (!ngramNextTerms.TryGetValue(ctx, out var set))
                        ngramNextTerms[ctx] = set = new HashSet<string>(StringComparer.Ordinal);
                    set.Add(text);
                }
                if (entries.Count == 0) localNgrams.Remove(ctx);
            }
        }

        // 9. App-category scene unigrams
        if (cache["scene_unigrams"] is JsonObject syncedScene)
        {
            foreach (var (rawCat, catNode) in syncedScene)
            {
                var cat = rawCat.Trim().ToLowerInvariant();
                if (cat.Length == 0 || catNode is not JsonObject codeTable) continue;
                foreach (var (rawCode, rows) in codeTable)
                {
                    var code = Normalize(rawCode);
                    if (code.Length == 0 || rows is not JsonArray entries) continue;
                    foreach (var entry in entries.OfType<JsonArray>())
                    {
                        if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                            !TryReadDouble(entry[1], out var val) || val <= 0) continue;
                        if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                            continue;
                        sceneScores[(cat, code, text)] = Math.Max(sceneScores.GetValueOrDefault((cat, code, text)), val);
                    }
                }
            }
        }

        var localSceneTimes = cache["local_scene_times"] as JsonObject;
        if (cache["local_scene_unigrams"] is JsonObject localScene)
        {
            foreach (var (rawCat, catNode) in localScene.ToArray())
            {
                var cat = rawCat.Trim().ToLowerInvariant();
                if (cat.Length == 0 || catNode is not JsonObject codeTable) { localScene.Remove(rawCat); continue; }
                foreach (var (rawCode, rows) in codeTable.ToArray())
                {
                    var code = Normalize(rawCode);
                    if (code.Length == 0 || rows is not JsonArray entries) { codeTable.Remove(rawCode); continue; }
                    foreach (var entry in entries.OfType<JsonArray>().ToArray())
                    {
                        if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                            !TryReadDouble(entry[1], out var val)) { entries.Remove(entry); continue; }
                        var tsKey = cat + "\t" + code + "\t" + text;
                        var ts = ReadTimestamp(localSceneTimes, tsKey);
                        double decayed = Decay(val, ts, now, LongTermHalfLifeSeconds);
                        if (decayed < 0.05 || IsDeleted("unigram_boost", code, text) ||
                            LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code) ||
                            IsStale(ts, code + "\t" + text, text))
                        {
                            entries.Remove(entry);
                            localSceneTimes?.Remove(tsKey);
                            continue;
                        }
                        sceneScores[(cat, code, text)] = Math.Min(15.0, sceneScores.GetValueOrDefault((cat, code, text)) + decayed);
                    }
                    if (entries.Count == 0) codeTable.Remove(rawCode);
                }
                if (codeTable.Count == 0) localScene.Remove(rawCat);
            }
        }

        // 10. Mixed CJK+ASCII terms
        if (cache["mixed_terms"] is JsonObject syncedMixed)
        {
            foreach (var (rawCode, rows) in syncedMixed)
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val) || val <= 0) continue;
                    if (IsDeleted("unigram_boost", code, text) || LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code))
                        continue;
                    mixedScores[(code, text)] = Math.Max(mixedScores.GetValueOrDefault((code, text)), val);
                }
            }
        }

        if (cache["local_mixed_terms"] is JsonObject localMixed)
        {
            foreach (var (rawCode, rows) in localMixed.ToArray())
            {
                var code = Normalize(rawCode);
                if (code.Length == 0 || rows is not JsonArray entries) { localMixed.Remove(rawCode); continue; }
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                {
                    if (entry.Count < 2 || entry[0] is not JsonValue w || !w.TryGetValue<string>(out var text) ||
                        !TryReadDouble(entry[1], out var val)) { entries.Remove(entry); continue; }
                    var tsKey = code + "\t" + text;
                    var ts = ReadTimestamp(localUniTimes, tsKey);
                    double decayed = Decay(val, ts, now, LongTermHalfLifeSeconds);
                    if (decayed < 0.05 || IsDeleted("unigram_boost", code, text) ||
                        LocalPrivacyGate.IsSensitive(text) || LocalPrivacyGate.IsSensitive(code) ||
                        IsStale(ts, tsKey, text))
                    {
                        entries.Remove(entry);
                        continue;
                    }
                    mixedScores[(code, text)] = Math.Max(mixedScores.GetValueOrDefault((code, text)), decayed);
                }
                if (entries.Count == 0) localMixed.Remove(rawCode);
            }
        }

        // 11. Remove confirmed/pinned entries from speculative sets
        foreach (var (code, set) in speculativeUnigrams.ToArray())
        {
            set.RemoveWhere(text => confirmedUnigrams.Contains((code, text)) || IsPinnedLocked(code, text));
            if (set.Count == 0) speculativeUnigrams.Remove(code);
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
        (group == "context_bigrams" && deleted.Any(id =>
            id == key || (!id.StartsWith("ctx\t", StringComparison.Ordinal) &&
                (id.EndsWith("\t" + text, StringComparison.Ordinal) || id.EndsWith("\t" + key, StringComparison.Ordinal)))));

    private bool IsPinnedLocked(string code, string text) =>
        code.Length > 0 && pinnedUnigrams.TryGetValue(code, out var p) && string.Equals(p, text, StringComparison.Ordinal);

    private bool IsContextBlockedLocked(string previous, string text) =>
        !string.IsNullOrEmpty(previous) && !string.IsNullOrEmpty(text) &&
        blockedContexts.Contains(previous + "\t" + text);

    private bool IsSpeculativeLocked(string code, string text) =>
        code.Length > 0 && !IsPinnedLocked(code, text) && !confirmedUnigrams.Contains((code, text)) &&
        speculativeUnigrams.TryGetValue(code, out var set) && set.Contains(text);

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
            foreach (var field in LocalFields)
                if (cache[field] != null)
                    next[field] = cache[field]!.DeepClone();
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

    private static string Normalize(string code) => LearningPolicy.Compact((code ?? "").Trim());
    private static int Length(string text) => new StringInfo(text).LengthInTextElements;

    private void RemoveFromScoredTable(string field, string code, string text)
    {
        if (cache[field] is not JsonObject table) return;
        foreach (var (k, node) in table.ToArray())
        {
            if (code.Length > 0 && !string.Equals(Normalize(k), code, StringComparison.Ordinal)) continue;
            if (node is not JsonArray entries) continue;
            foreach (var entry in entries.OfType<JsonArray>().ToArray())
                if (entry.Count >= 1 && (string?)entry[0] == text) entries.Remove(entry);
            if (entries.Count == 0) table.Remove(k);
        }
    }

    private void RemoveFromSpeculativeTable(string field, string code, string text)
    {
        if (cache[field] is not JsonObject table) return;
        foreach (var (k, node) in table.ToArray())
        {
            if (code.Length > 0 && !string.Equals(Normalize(k), code, StringComparison.Ordinal)) continue;
            if (node is not JsonArray entries) continue;
            foreach (var entry in entries.OfType<JsonValue>().ToArray())
                if (entry.TryGetValue<string>(out var w) && w == text) entries.Remove(entry);
            if (entries.Count == 0) table.Remove(k);
        }
    }

    private void UpsertLocalScore(string tableField, string timeField, string key, string word,
        double delta, double cap, double halfLife, double now, string? tsKeyOverride = null)
    {
        var table = (JsonObject)(cache[tableField] ??= new JsonObject());
        var list = (JsonArray)(table[key] ??= new JsonArray());
        var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == word);
        var tsKey = tsKeyOverride ?? (key + "\t" + word);
        double prevTs = ReadTimestamp(cache[timeField] as JsonObject, tsKey);
        double prevVal = row != null && TryReadDouble(row[1], out var old) ? Decay(old, prevTs, now, halfLife) : 0;
        double next = Math.Min(cap, Math.Max(0, prevVal + delta));
        if (row == null)
        {
            row = new JsonArray(word, next);
            list.Add(row);
        }
        else
        {
            row[1] = next;
        }
        WriteTimestamp(timeField, tsKey, now);
    }

    private void NudgeLocalRow(string field, string key, string word, double delta)
    {
        if (cache[field] is not JsonObject table || table[key] is not JsonArray entries) return;
        var row = entries.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == word);
        if (row == null || !TryReadDouble(row[1], out var old)) return;
        double next = Math.Max(0, old + delta);
        row[1] = next;
    }

    internal void RegisterSpeculativePhrase(string code, string text, double? nowSeconds = null)
    {
        code = Normalize(code);
        text = (text ?? "").Trim();
        if (code.Length == 0 || text.Length == 0 || text.Length > 24 ||
            LocalPrivacyGate.IsSensitive(code) || LocalPrivacyGate.IsSensitive(text))
            return;
        lock (gate)
        {
            if (IsDeleted("unigram_boost", code, text) || IsPinnedLocked(code, text) || confirmedUnigrams.Contains((code, text)))
                return;
            double now = NowSeconds(nowSeconds);
            var table = (JsonObject)(cache["local_speculative_unigrams"] ??= new JsonObject());
            var list = (JsonArray)(table[code] ??= new JsonArray());
            if (!list.OfType<JsonValue>().Any(v => v.TryGetValue<string>(out var w) && w == text))
                list.Add(text);
            WriteTimestamp("local_speculative_times", code + "\t" + text, now);
            if (!speculativeUnigrams.TryGetValue(code, out var set))
                speculativeUnigrams[code] = set = new HashSet<string>(StringComparer.Ordinal);
            set.Add(text);
            Save();
        }
    }

    internal void PinLocal(string code, string text, double? nowSeconds = null)
    {
        code = Normalize(code);
        text = (text ?? "").Trim();
        if (code.Length == 0 || text.Length == 0 || text.Length > 24 ||
            LocalPrivacyGate.IsSensitive(code) || LocalPrivacyGate.IsSensitive(text))
            return;
        lock (gate)
        {
            if (IsDeleted("unigram_boost", code, text)) return;
            double now = NowSeconds(nowSeconds);
            ((JsonObject)(cache["local_pinned_unigrams"] ??= new JsonObject()))[code] = text;
            WriteTimestamp("local_pin_times", code, now);
            if (cache["local_reset_stamps"] is JsonObject lrs)
            {
                if (TryReadLong(lrs["pin\t" + code], out var pt) && pt <= (long)now) lrs.Remove("pin\t" + code);
                if (TryReadLong(lrs[code + "\t" + text], out var kt) && kt <= (long)now) lrs.Remove(code + "\t" + text);
            }
            RemoveFromScoredTable("local_demoted_unigrams", code, text);
            RemoveFromScoredTable("demoted_unigrams", code, text);
            RemoveTimestamp("local_demotion_times", code + "\t" + text);
            RemoveFromSpeculativeTable("local_speculative_unigrams", code, text);
            RemoveFromSpeculativeTable("speculative_unigrams", code, text);
            RemoveTimestamp("local_speculative_times", code + "\t" + text);
            Index(now);
            Save();
        }
    }

    internal void UnpinLocal(string code, double? nowSeconds = null)
    {
        code = Normalize(code);
        if (code.Length == 0) return;
        lock (gate)
        {
            double now = NowSeconds(nowSeconds);
            long ts = (long)Math.Ceiling(now);
            (cache["local_pinned_unigrams"] as JsonObject)?.Remove(code);
            RemoveTimestamp("local_pin_times", code);
            (cache["pinned_unigrams"] as JsonObject)?.Remove(code);
            ((JsonObject)(cache["local_reset_stamps"] ??= new JsonObject()))["pin\t" + code] = ts;
            Index(now);
            Save();
        }
    }

    internal void DemoteLocal(string code, string text, double? nowSeconds = null)
    {
        code = Normalize(code);
        text = (text ?? "").Trim();
        if (code.Length == 0 || text.Length == 0 || text.Length > 120 ||
            LocalPrivacyGate.IsSensitive(code) || LocalPrivacyGate.IsSensitive(text))
            return;
        lock (gate)
        {
            double now = NowSeconds(nowSeconds);
            long ts = (long)Math.Ceiling(now);
            if (IsPinnedLocked(code, text))
            {
                (cache["local_pinned_unigrams"] as JsonObject)?.Remove(code);
                RemoveTimestamp("local_pin_times", code);
                (cache["pinned_unigrams"] as JsonObject)?.Remove(code);
                ((JsonObject)(cache["local_reset_stamps"] ??= new JsonObject()))["pin\t" + code] = ts;
            }
            if (cache["local_unigram_boost"] is JsonObject localUni && localUni[code] is JsonArray uniRows)
            {
                var row = uniRows.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == text);
                if (row != null && TryReadDouble(row[1], out var old))
                    row[1] = Math.Round(old * 0.3, 4);
            }
            RemoveFromScoredTable("local_short_term_unigrams", code, text);
            RemoveFromScoredTable("short_term_unigrams", code, text);
            RemoveTimestamp("local_short_term_times", code + "\t" + text);
            RemoveFromSpeculativeTable("local_speculative_unigrams", code, text);
            RemoveFromSpeculativeTable("speculative_unigrams", code, text);
            RemoveTimestamp("local_speculative_times", code + "\t" + text);
            UpsertLocalScore("local_demoted_unigrams", "local_demotion_times", code, text, 3.0, 5.0, DemoteHalfLifeSeconds, now);
            Index(now);
            Save();
        }
    }

    internal void ResetLocal(string code, string text, double? nowSeconds = null)
    {
        code = Normalize(code);
        text = (text ?? "").Trim();
        if (text.Length == 0 || text.Length > 120) return;
        lock (gate)
        {
            double now = NowSeconds(nowSeconds);
            long ts = (long)Math.Ceiling(now);
            var lrs = (JsonObject)(cache["local_reset_stamps"] ??= new JsonObject());
            lrs[code.Length > 0 ? code + "\t" + text : text] = ts;

            foreach (var field in new[]
            {
                "local_unigram_boost", "unigram_boost",
                "local_short_term_unigrams", "short_term_unigrams",
                "local_demoted_unigrams", "demoted_unigrams",
                "local_mixed_terms", "mixed_terms",
            })
                RemoveFromScoredTable(field, code, text);

            foreach (var field in new[] { "local_speculative_unigrams", "speculative_unigrams" })
                RemoveFromSpeculativeTable(field, code, text);

            foreach (var pinField in new[] { "local_pinned_unigrams", "pinned_unigrams" })
            {
                if (cache[pinField] is not JsonObject pinTable) continue;
                foreach (var (pcode, pval) in pinTable.ToArray())
                {
                    if (pval is JsonValue v && v.TryGetValue<string>(out var ptext) && ptext == text &&
                        (code.Length == 0 || string.Equals(Normalize(pcode), code, StringComparison.Ordinal)))
                    {
                        pinTable.Remove(pcode);
                        RemoveTimestamp("local_pin_times", Normalize(pcode));
                        lrs["pin\t" + Normalize(pcode)] = ts;
                    }
                }
            }

            foreach (var sceneField in new[] { "local_scene_unigrams", "scene_unigrams" })
            {
                if (cache[sceneField] is not JsonObject sceneTable) continue;
                foreach (var (cat, catNode) in sceneTable.ToArray())
                {
                    if (catNode is not JsonObject codeTable) continue;
                    foreach (var (k, node) in codeTable.ToArray())
                    {
                        if (code.Length > 0 && !string.Equals(Normalize(k), code, StringComparison.Ordinal)) continue;
                        if (node is not JsonArray entries) continue;
                        foreach (var entry in entries.OfType<JsonArray>().ToArray())
                            if (entry.Count >= 1 && (string?)entry[0] == text) entries.Remove(entry);
                        if (entries.Count == 0) codeTable.Remove(k);
                    }
                    if (codeTable.Count == 0) sceneTable.Remove(cat);
                }
            }

            Index(now);
            Save();
        }
    }

    internal void BlockContextLocal(string previous, string text, double? nowSeconds = null)
    {
        previous = (previous ?? "").Trim();
        text = (text ?? "").Trim();
        if (previous.Length == 0 || text.Length == 0 || previous.Length > 120 || text.Length > 120 ||
            LocalPrivacyGate.IsSensitive(previous) || LocalPrivacyGate.IsSensitive(text))
            return;
        lock (gate)
        {
            double now = NowSeconds(nowSeconds);
            long ts = (long)Math.Ceiling(now);
            string ctxKey = "ctx\t" + previous + "\t" + text;
            ((JsonObject)(cache["local_deleted_ids"] ??= new JsonObject()))[ctxKey] = ts;
            ((JsonObject)(cache["local_reset_stamps"] ??= new JsonObject()))[ctxKey] = ts;

            foreach (var field in new[] { "local_context_bigrams", "context_bigrams", "local_context_ngrams", "context_ngrams" })
            {
                if (cache[field] is not JsonObject table || table[previous] is not JsonArray entries) continue;
                foreach (var entry in entries.OfType<JsonArray>().ToArray())
                    if (entry.Count >= 1 && (string?)entry[0] == text) entries.Remove(entry);
                if (entries.Count == 0) table.Remove(previous);
            }
            RemoveTimestamp("local_bigram_times", previous + "\t" + text);
            RemoveTimestamp("local_context_ngram_times", previous + "\t" + text);
            Index(now);
            Save();
        }
    }

    internal void BlockLocalTerm(string word)
    {
        word = (word ?? "").Trim();
        if (word.Length == 0 || word.Length > 120 || LocalPrivacyGate.IsSensitive(word)) return;
        lock (gate)
        {
            var localDeleted = (JsonObject)(cache["local_deleted_ids"] ??= new JsonObject());
            localDeleted[word] = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            foreach (var field in new[]
            {
                "local_unigram_boost", "local_short_term_unigrams", "local_demoted_unigrams", "local_mixed_terms"
            })
                RemoveFromScoredTable(field, "", word);
            RemoveFromSpeculativeTable("local_speculative_unigrams", "", word);
            if (cache["local_pinned_unigrams"] is JsonObject localPins)
            {
                foreach (var (pcode, pval) in localPins.ToArray())
                    if (pval is JsonValue v && v.TryGetValue<string>(out var ptext) && ptext == word)
                    {
                        localPins.Remove(pcode);
                        RemoveTimestamp("local_pin_times", Normalize(pcode));
                    }
            }
            foreach (var biField in new[] { "local_context_bigrams", "local_context_ngrams" })
            {
                if (cache[biField] is not JsonObject localBi) continue;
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

    internal bool IsPinned(string code, string text)
    {
        lock (gate) return IsPinnedLocked(Normalize(code), (text ?? "").Trim());
    }

    internal bool IsContextBlocked(string previous, string text)
    {
        lock (gate) return IsContextBlockedLocked((previous ?? "").Trim(), (text ?? "").Trim());
    }

    internal bool IsSpeculative(string code, string text)
    {
        lock (gate) return IsSpeculativeLocked(Normalize(code), (text ?? "").Trim());
    }

    internal void RecordMisselect(string code, string wrongText, string rightText,
        int wrongRank = 1, string previous = "", string category = "", double? nowSeconds = null)
    {
        code = Normalize(code);
        wrongText = (wrongText ?? "").Trim();
        rightText = (rightText ?? "").Trim();
        previous = (previous ?? "").Trim();
        category = (category ?? "").Trim().ToLowerInvariant();
        if (code.Length == 0 || wrongText.Length == 0 || rightText.Length == 0 || wrongText == rightText)
            return;
        if (new[] { code, wrongText, rightText, previous }.Any(LocalPrivacyGate.IsSensitive))
            return;

        lock (gate)
        {
            double now = NowSeconds(nowSeconds);

            // 1. Roll back wrongText's local boosts, clear short-term & speculative, add bounded demotion (+1.5, cap 4.5)
            double rollback = wrongRank <= 1 ? -0.5 : -1.5;
            NudgeLocalRow("local_unigram_boost", code, wrongText, rollback);
            RemoveFromScoredTable("local_short_term_unigrams", code, wrongText);
            RemoveFromScoredTable("short_term_unigrams", code, wrongText);
            RemoveTimestamp("local_short_term_times", code + "\t" + wrongText);
            RemoveFromSpeculativeTable("local_speculative_unigrams", code, wrongText);
            RemoveFromSpeculativeTable("speculative_unigrams", code, wrongText);
            RemoveTimestamp("local_speculative_times", code + "\t" + wrongText);

            if (category.Length > 0 && cache["local_scene_unigrams"] is JsonObject localScene &&
                localScene[category] is JsonObject catTable && catTable[code] is JsonArray sceneRows)
            {
                var row = sceneRows.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == wrongText);
                if (row != null && TryReadDouble(row[1], out var oldScene))
                    row[1] = Math.Max(0, oldScene - 1.2);
            }

            if (!IsPinnedLocked(code, wrongText))
            {
                UpsertLocalScore("local_demoted_unigrams", "local_demotion_times", code, wrongText,
                    1.5, 4.5, DemoteHalfLifeSeconds, now);
            }

            // 2. Boost rightText
            if (!IsDeleted("unigram_boost", code, rightText) &&
                (!MixedInputHelper.IsShortASCIIGuarded(code, rightText) || IsPinnedLocked(code, rightText)))
            {
                AddLocalBoostRow("unigram_boost", code, rightText, 2.0, null, now);
                UpsertLocalScore("local_short_term_unigrams", "local_short_term_times", code, rightText,
                    2.0, 6.0, ShortTermHalfLifeSeconds, now);
                if (category.Length > 0)
                {
                    var ls = (JsonObject)(cache["local_scene_unigrams"] ??= new JsonObject());
                    var ct = (JsonObject)(ls[category] ??= new JsonObject());
                    var list = (JsonArray)(ct[code] ??= new JsonArray());
                    var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == rightText);
                    var tsKey = category + "\t" + code + "\t" + rightText;
                    double prevTs = ReadTimestamp(cache["local_scene_times"] as JsonObject, tsKey);
                    double prevVal = row != null && TryReadDouble(row[1], out var old) ? Decay(old, prevTs, now, LongTermHalfLifeSeconds) : 0;
                    double next = Math.Min(15.0, prevVal + 1.2);
                    if (row == null) list.Add(new JsonArray(rightText, next));
                    else row[1] = next;
                    WriteTimestamp("local_scene_times", tsKey, now);
                }
                RemoveFromScoredTable("local_demoted_unigrams", code, rightText);
                RemoveFromScoredTable("demoted_unigrams", code, rightText);
                RemoveTimestamp("local_demotion_times", code + "\t" + rightText);
                RemoveFromSpeculativeTable("local_speculative_unigrams", code, rightText);
                RemoveFromSpeculativeTable("speculative_unigrams", code, rightText);
                RemoveTimestamp("local_speculative_times", code + "\t" + rightText);
            }

            // 3. Update context bigrams (previous -> wrongText reduced, previous -> rightText boosted)
            if (previous.Length > 0 && Length(previous) <= 6)
            {
                NudgeLocalRow("local_context_bigrams", previous, wrongText, -0.8);
                if (Length(rightText) <= 6 && !IsDeleted("context_bigrams", previous, rightText) &&
                    !IsContextBlockedLocked(previous, rightText))
                {
                    AddLocalBoostRow("context_bigrams", previous, rightText, 1.0, null, now);
                }
            }

            Index(now);
            Save();
        }
    }

    internal string[] SuggestPersonalTerms(string code, int maxCount = 2, string previous = "",
        Func<string, bool>? allowed = null, int minLength = 1)
    {
        code = Normalize(code);
        if (code.Length == 0 || maxCount <= 0 || allowed?.Invoke(code) == false ||
            allowed?.Invoke(previous) == false) return [];
        lock (gate)
        {
            var candidates = pinyin.Candidates(code);
            if (mixedScores.Count > 0)
            {
                foreach (var (mCode, mWord) in mixedScores.Keys)
                    if (mCode == code) candidates.Add(mWord);
            }
            return candidates
                .Where(word => word.Length >= minLength &&
                    !IsDeleted("unigram_boost", code, word) &&
                    allowed?.Invoke(word) != false &&
                    (!MixedInputHelper.IsShortASCIIGuarded(code, word) || IsPinnedLocked(code, word)))
                .Select(word =>
                {
                    double weight = Math.Max(pinyin.Score(code, word, allowed), mixedScores.GetValueOrDefault((code, word)));
                    double ctx = IsContextBlockedLocked(previous, word) ? 0 : scores.GetValueOrDefault(("context_bigrams", previous, word));
                    return (Word: word, Weight: weight, Context: ctx);
                })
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
        SessionPreferences? hints, string category, bool personalize, Func<string, bool> allowed, bool recall,
        string prevContext = "", double? nowSeconds = null)
    {
        lock (gate)
        {
            var cleanCode = Normalize(code);
            var combinedList = new List<string>(items);
            string[] personal = [];

            if (personalize && cleanCode.Length > 0)
            {
                // Active pin is injected if missing and guaranteed to rank at index 0.
                if (pinnedUnigrams.TryGetValue(cleanCode, out var pinText) &&
                    !IsDeleted("unigram_boost", cleanCode, pinText) &&
                    allowed?.Invoke(pinText) != false &&
                    !combinedList.Contains(pinText))
                {
                    combinedList.Add(pinText);
                }

                if (recall && cleanCode.Length >= 2)
                {
                    personal = SuggestPersonalTerms(cleanCode, 2, previous, allowed, minLength: 2);
                    foreach (var w in personal)
                        if (!combinedList.Contains(w)) combinedList.Add(w);

                    if (speculativeUnigrams.TryGetValue(cleanCode, out var specSet))
                    {
                        int addedSpec = 0;
                        foreach (var sw in specSet)
                        {
                            if (addedSpec >= 2) break;
                            if (!IsSpeculativeLocked(cleanCode, sw) || IsDeleted("unigram_boost", cleanCode, sw) ||
                                allowed?.Invoke(sw) == false || MixedInputHelper.IsShortASCIIGuarded(cleanCode, sw) ||
                                combinedList.Contains(sw))
                                continue;
                            combinedList.Add(sw);
                            addedSpec++;
                        }
                    }
                }
            }

            string[] combined = combinedList.ToArray();
            var order = Rank(combined, code, previous, hints, category, personalize, allowed, personal, prevContext, nowSeconds)
                .Where(i => !IsBlocked(code, combined[i])).Take(9).ToArray();
            return (order.Select(i => combined[i]).ToArray(), order.Select(i => i < items.Length ? i : -2).ToArray());
        }
    }

    internal string[] TopNextTerms(string previous, int limit = 8)
    {
        previous = (previous ?? "").Trim();
        if (previous.Length == 0 || limit <= 0) return [];
        lock (gate)
        {
            var best = new Dictionary<string, (int ContextLen, double Weight)>(StringComparer.Ordinal);

            void Consider(string ctx, string word, double weight, int ctxLen)
            {
                if (IsDeleted("context_bigrams", ctx, word) || IsContextBlockedLocked(ctx, word) ||
                    IsContextBlockedLocked(previous, word) || LocalPrivacyGate.IsSensitive(word))
                    return;
                if (!best.TryGetValue(word, out var cur) || ctxLen > cur.ContextLen ||
                    (ctxLen == cur.ContextLen && weight > cur.Weight))
                {
                    best[word] = (ctxLen, weight);
                }
            }

            string han = TrailingHan(previous, 12);
            for (int len = Math.Min(12, han.Length); len >= 1; len--)
            {
                string sub = han[^len..];
                if (len >= 2 && ngramNextTerms.TryGetValue(sub, out var nWords))
                {
                    foreach (var w in nWords)
                    {
                        double sc = contextNgramScores.GetValueOrDefault((sub, w));
                        if (sc >= 0.5) Consider(sub, w, sc, len);
                    }
                }
                if (nextTerms.TryGetValue(sub, out var bWords))
                {
                    foreach (var w in bWords)
                    {
                        double sc = scores.GetValueOrDefault(("context_bigrams", sub, w));
                        if (sc >= 0.8) Consider(sub, w, sc, len);
                    }
                }
            }

            if (!string.Equals(previous, han, StringComparison.Ordinal) &&
                nextTerms.TryGetValue(previous, out var exactWords))
            {
                foreach (var w in exactWords)
                {
                    double sc = scores.GetValueOrDefault(("context_bigrams", previous, w));
                    if (sc >= 0.8) Consider(previous, w, sc, previous.Length);
                }
            }

            return best
                .OrderByDescending(kv => kv.Value.ContextLen)
                .ThenByDescending(kv => kv.Value.Weight)
                .ThenBy(kv => kv.Key, StringComparer.Ordinal)
                .Take(limit)
                .Select(kv => kv.Key)
                .ToArray();
        }
    }

    internal int[] Rank(IReadOnlyList<string> words, string code, string previous,
        SessionPreferences? hints = null, string category = "",
        bool personalize = true, Func<string, bool>? allowed = null, string[]? personal = null,
        string prevContext = "", double? nowSeconds = null)
    {
        code = Normalize(code);
        previous = (previous ?? "").Trim();
        bool initials = code.Length >= 2 && code.All("bcdfghjklmnpqrstvwxyz".Contains);
        string cleanCtx = TrailingHan(string.IsNullOrEmpty(prevContext) ? previous : prevContext, 12);
        string cleanCat = (category ?? "").Trim().ToLowerInvariant();

        lock (gate)
        {
            double evalNow = nowSeconds ?? lastIndexedAt;
            var order = Enumerable.Range(0, words.Count).OrderByDescending(i =>
            {
                string w = words[i];
                // Score recalled and already visible personal terms from the same position.
                bool recalled = personal?.Contains(w) == true;
                bool speculative = personalize && code.Length > 0 && IsSpeculativeLocked(code, w);
                int position = recalled ? 0 : (speculative ? Math.Min(i, 1) : i);
                double baseline = words.Count - position + (initials && Length(w) == code.Length ? 2.5 : 0);
                if (!personalize || IsDeleted("unigram_boost", code, w) || allowed?.Invoke(w) == false)
                    return (0, 0d, baseline);

                if (IsPinnedLocked(code, w))
                    return (1, double.MaxValue, baseline + 1000.0);

                // Short-ASCII guard: never auto-boost short pure-ASCII candidates unless pinned.
                if (MixedInputHelper.IsShortASCIIGuarded(code, w))
                    return (0, 0d, baseline);

                double u = pinyin.Score(code, w, allowed);
                double uBoost = u >= 1.2 ? Math.Min(12.0, u * 1.45 + 0.8) : (u >= 0.4 ? u * 0.8 : 0.0);

                double shortScore = shortTermScores.GetValueOrDefault((code, w));
                if (nowSeconds.HasValue && evalNow > lastIndexedAt && shortScore > 0)
                    shortScore = Decay(shortScore, lastIndexedAt, evalNow, ShortTermHalfLifeSeconds);
                double shortBoost = shortScore >= 0.8 ? Math.Min(3.0, shortScore * 0.65) : 0.0;

                // Longest-match multi-word context n-grams (12..2 chars) + context bigrams, skipping blocked contexts.
                double ngramScore = 0;
                for (int len = Math.Min(12, cleanCtx.Length); len >= 2; len--)
                {
                    string sub = cleanCtx[^len..];
                    if (IsContextBlockedLocked(sub, w)) continue;
                    if (contextNgramScores.TryGetValue((sub, w), out var ns) && ns >= 0.5)
                    {
                        ngramScore = ns;
                        break;
                    }
                }
                double b = previous.Length > 0 && !IsContextBlockedLocked(previous, w)
                    ? scores.GetValueOrDefault(("context_bigrams", previous, w))
                    : 0;
                double ctxScore = Math.Max(ngramScore, b);
                double bBoost = ctxScore >= 0.8 ? Math.Min(8.0, ctxScore * 1.2)
                    : (ngramScore >= 0.5 ? Math.Min(8.0, ngramScore * 1.1) : 0.0);

                double sessionScene = hints?.Boost(category ?? "", code, w) ?? 0;
                double syncedScene = cleanCat.Length > 0 ? sceneScores.GetValueOrDefault((cleanCat, code, w)) : 0;
                double sceneBoost = sessionScene + (syncedScene >= 0.8 ? Math.Min(4.0, syncedScene * 0.8) : 0.0);

                double mixed = mixedScores.GetValueOrDefault((code, w));
                double mixedBoost = mixed >= 0.4 && uBoost <= 0 ? Math.Min(6.0, mixed * 1.2) : 0.0;

                double penalty = demotedPenalties.GetValueOrDefault((code, w));
                if (nowSeconds.HasValue && evalNow > lastIndexedAt && penalty > 0)
                    penalty = Decay(penalty, lastIndexedAt, evalNow, DemoteHalfLifeSeconds);
                double demotePenalty = penalty * 2.5;

                double total = baseline + sceneBoost + uBoost + shortBoost + bBoost + mixedBoost - demotePenalty;
                return (0, recalled && ctxScore >= 0.8 ? ctxScore : 0d, total);
            }).ToList();

            // Post-sort anti-pollution invariant: speculative terms may enter slots 2..5
            // (indices 1..4) but MUST NEVER displace an existing non-speculative Top-1.
            if (personalize && code.Length > 0 && order.Count >= 2 && IsSpeculativeLocked(code, words[order[0]]))
            {
                int firstReal = order.FindIndex(1, idx => !IsSpeculativeLocked(code, words[idx]));
                if (firstReal > 0)
                {
                    int winner = order[firstReal];
                    order.RemoveAt(firstReal);
                    order.Insert(0, winner);
                }
            }

            return order.ToArray();
        }
    }

    private void AddLocalBoostRow(string group, string key, string word, double delta, string? eventId, double now)
    {
        if (key.Length == 0 || IsDeleted(group, key, word)) return;
        if (group == "context_bigrams" && IsContextBlockedLocked(key, word)) return;
        var table = (JsonObject)(cache["local_" + group] ??= new JsonObject());
        var list = (JsonArray)(table[key] ??= new JsonArray());
        var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == word);
        if (row == null) { row = new JsonArray(word, 0.0); list.Add(row); }
        TryReadDouble(row[1], out var old);
        var next = Math.Min(30, old + delta);
        if (row.Count == 2)
        {
            row.Add(new JsonObject());
            row.Add(0d);
            row.Add(0L);
        }
        if (eventId != null) row[2]![eventId] = next - old;
        row[1] = next;
        WriteTimestamp(group == "unigram_boost" ? "local_unigram_times" : "local_bigram_times", key + "\t" + word, now);
        var id = (group, key, word);
        var updated = scores.GetValueOrDefault(id) + next - old;
        scores[id] = updated;
        IndexScore(group, key, word, updated);
    }

    internal void Record(string code, string word, int rank, string previous, string? eventId = null,
        string top1 = "", string prevContext = "", string category = "", double? nowSeconds = null)
    {
        word = (word ?? "").Trim();
        previous = (previous ?? "").Trim();
        top1 = (top1 ?? "").Trim();
        prevContext = (prevContext ?? "").Trim();
        category = (category ?? "").Trim().ToLowerInvariant();
        if (word.Length == 0 || new[] { code ?? "", word, previous, top1, prevContext }.Any(LocalPrivacyGate.IsSensitive))
            return;

        lock (gate)
        {
            double now = NowSeconds(nowSeconds);
            string cleanCode = Normalize(code ?? "");
            bool shortAsciiGuarded = MixedInputHelper.IsShortASCIIGuarded(cleanCode, word);

            if (cleanCode.Length > 0 && !shortAsciiGuarded && !IsDeleted("unigram_boost", cleanCode, word))
            {
                // Confirming a commit removes speculative status.
                RemoveFromSpeculativeTable("local_speculative_unigrams", cleanCode, word);
                RemoveFromSpeculativeTable("speculative_unigrams", cleanCode, word);
                RemoveTimestamp("local_speculative_times", cleanCode + "\t" + word);
                if (speculativeUnigrams.TryGetValue(cleanCode, out var specSet))
                {
                    specSet.Remove(word);
                    if (specSet.Count == 0) speculativeUnigrams.Remove(cleanCode);
                }
                confirmedUnigrams.Add((cleanCode, word));

                AddLocalBoostRow("unigram_boost", cleanCode, word, rank > 1 ? 1.5 : 0.4, eventId, now);

                // Short-term hot memory (24h half-life)
                double shortDelta = rank > 1 ? 1.2 : 0.4;
                UpsertLocalScore("local_short_term_unigrams", "local_short_term_times", cleanCode, word,
                    shortDelta, 6.0, ShortTermHalfLifeSeconds, now);
                shortTermScores[(cleanCode, word)] = Math.Min(6.0, shortTermScores.GetValueOrDefault((cleanCode, word)) + shortDelta);

                // Scene preference
                if (category.Length > 0)
                {
                    double sceneDelta = rank > 1 ? 1.2 : 0.35;
                    var ls = (JsonObject)(cache["local_scene_unigrams"] ??= new JsonObject());
                    var ct = (JsonObject)(ls[category] ??= new JsonObject());
                    var list = (JsonArray)(ct[cleanCode] ??= new JsonArray());
                    var row = list.OfType<JsonArray>().FirstOrDefault(x => x.Count >= 2 && (string?)x[0] == word);
                    var tsKey = category + "\t" + cleanCode + "\t" + word;
                    double prevTs = ReadTimestamp(cache["local_scene_times"] as JsonObject, tsKey);
                    double prevVal = row != null && TryReadDouble(row[1], out var old) ? Decay(old, prevTs, now, LongTermHalfLifeSeconds) : 0;
                    double next = Math.Min(15.0, prevVal + sceneDelta);
                    if (row == null) list.Add(new JsonArray(word, next));
                    else row[1] = next;
                    WriteTimestamp("local_scene_times", tsKey, now);
                    sceneScores[(category, cleanCode, word)] = Math.Min(15.0, sceneScores.GetValueOrDefault((category, cleanCode, word)) + sceneDelta);
                }

                // Mixed CJK+ASCII personal terms
                if (!word.All(IsHan) && MixedInputHelper.IsValidPersonalTerm(word))
                {
                    double mixedDelta = rank > 1 ? 1.5 : 0.4;
                    UpsertLocalScore("local_mixed_terms", "local_unigram_times", cleanCode, word,
                        mixedDelta, 30.0, LongTermHalfLifeSeconds, now);
                    mixedScores[(cleanCode, word)] = Math.Min(30.0, mixedScores.GetValueOrDefault((cleanCode, word)) + mixedDelta);
                }

                // Homophone competition: gently nudge down competing top1 when rank > 1
                if (rank > 1 && top1.Length > 0 && top1 != word && !IsPinnedLocked(cleanCode, top1))
                {
                    NudgeLocalRow("local_unigram_boost", cleanCode, top1, -0.35);
                    RemoveFromScoredTable("local_short_term_unigrams", cleanCode, top1);
                    RemoveTimestamp("local_short_term_times", cleanCode + "\t" + top1);
                    shortTermScores.Remove((cleanCode, top1));
                    if (scores.TryGetValue(("unigram_boost", cleanCode, top1), out var t1Score))
                    {
                        var nudged = Math.Max(0, t1Score - 0.35);
                        if (nudged > 0)
                        {
                            scores[("unigram_boost", cleanCode, top1)] = nudged;
                            pinyin.Add(cleanCode, top1, nudged);
                        }
                        else
                        {
                            Index(now);
                        }
                    }
                }
            }

            if (previous.Length > 0 && Length(previous) <= 6 && Length(word) <= 6 && !IsContextBlockedLocked(previous, word))
                AddLocalBoostRow("context_bigrams", previous, word, 1.0, eventId, now);

            // Multi-word context n-gram (2..12 CJK chars)
            string cleanCtx = TrailingHan(prevContext, 12);
            if (IsValidHanContext(cleanCtx) && !IsDeleted("context_bigrams", cleanCtx, word) &&
                !IsContextBlockedLocked(cleanCtx, word))
            {
                UpsertLocalScore("local_context_ngrams", "local_context_ngram_times", cleanCtx, word,
                    1.0, 30.0, LongTermHalfLifeSeconds, now);
                contextNgramScores[(cleanCtx, word)] = Math.Min(30.0, contextNgramScores.GetValueOrDefault((cleanCtx, word)) + 1.0);
                if (!ngramNextTerms.TryGetValue(cleanCtx, out var set))
                    ngramNextTerms[cleanCtx] = set = new HashSet<string>(StringComparer.Ordinal);
                set.Add(word);
            }

            Save();
        }
    }
}
