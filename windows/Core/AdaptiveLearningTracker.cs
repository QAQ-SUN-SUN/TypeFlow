using System.IO;
using System.Text;
using System.Text.Json;

namespace TypeFlow.Core;

internal sealed class ConsecutivePhraseTracker
{
    private const double ChainTimeoutSeconds = 8.0;
    private const double HalfLifeSeconds = 14.0 * 24.0 * 3600.0;
    private const double PromotionThreshold = 2.85;
    private const int MaxChainLength = 3;
    private const int MaxStoredChains = 500;

    private sealed class StoredPhrase
    {
        public double Count { get; set; }
        public double UpdatedAt { get; set; }
    }

    public static ConsecutivePhraseTracker Shared { get; } = new();

    private readonly object gate = new();
    private string storagePath;
    private Dictionary<string, StoredPhrase> stored = new(StringComparer.Ordinal);
    private readonly List<(string Code, string Text)> activeChain = [];
    private double lastSegmentTime;

    internal ConsecutivePhraseTracker()
        : this(ScopePath("default"))
    {
    }

    internal ConsecutivePhraseTracker(string storagePath)
    {
        this.storagePath = storagePath;
        LoadLocked();
    }

    internal void SelectScope(string scope)
    {
        var normalized = string.IsNullOrWhiteSpace(scope) ? "default" : scope.Trim();
        var nextPath = ScopePath(normalized);
        lock (gate)
        {
            if (string.Equals(storagePath, nextPath, StringComparison.OrdinalIgnoreCase))
                return;
            storagePath = nextPath;
            activeChain.Clear();
            lastSegmentTime = 0;
            LoadLocked();
        }
    }

    internal void ResetChain()
    {
        lock (gate)
        {
            activeChain.Clear();
            lastSegmentTime = 0;
        }
    }

    internal List<(string Code, string Phrase)> RecordCommit(string code, string text, double? nowSeconds = null)
    {
        var promoted = new List<(string Code, string Phrase)>();
        var now = nowSeconds ?? NowSeconds();
        var cleanCode = CompactLowerCode(code);

        lock (gate)
        {
            if (!IsValidHanSegment(text) || !IsAlignedSegment(cleanCode, text))
            {
                activeChain.Clear();
                lastSegmentTime = 0;
                return promoted;
            }

            if (activeChain.Count > 0 && now - lastSegmentTime > ChainTimeoutSeconds)
                activeChain.Clear();

            activeChain.Add((cleanCode, text));
            if (activeChain.Count > MaxChainLength)
                activeChain.RemoveAt(0);
            lastSegmentTime = now;

            bool dirty = false;
            for (int span = 2; span <= activeChain.Count; span++)
            {
                int start = activeChain.Count - span;
                var codeBuilder = new StringBuilder();
                var phraseBuilder = new StringBuilder();
                for (int i = start; i < activeChain.Count; i++)
                {
                    codeBuilder.Append(activeChain[i].Code);
                    phraseBuilder.Append(activeChain[i].Text);
                }

                var combinedCode = codeBuilder.ToString();
                var combinedPhrase = phraseBuilder.ToString();
                if (combinedPhrase.Length is < 3 or > 6)
                    continue;
                if (PersonalPinyinIndex.Align(combinedCode, combinedPhrase) == null)
                    continue;

                var key = combinedCode + "\t" + combinedPhrase;
                double nextCount = 1.0;
                if (stored.TryGetValue(key, out var existing))
                {
                    var elapsed = Math.Max(0.0, now - existing.UpdatedAt);
                    var decayed = existing.Count * Math.Pow(0.5, elapsed / HalfLifeSeconds);
                    nextCount = decayed + 1.0;
                }

                stored[key] = new StoredPhrase { Count = nextCount, UpdatedAt = now };
                dirty = true;

                if (nextCount >= PromotionThreshold)
                    promoted.Add((combinedCode, combinedPhrase));
            }

            if (dirty)
            {
                PruneLocked(now);
                SaveLocked();
            }
        }

        return promoted;
    }

    private static string ScopePath(string scope) =>
        Path.Combine(LearningSyncManager.Root, "learning", scope, "phrases.json");

    private static double NowSeconds() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;

    private static string CompactLowerCode(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        var sb = new StringBuilder(raw.Length);
        foreach (var ch in raw)
        {
            if (ch is ' ' or '\'' or '\t' or '\r' or '\n') continue;
            var lower = char.ToLowerInvariant(ch);
            if (!char.IsAsciiLetterLower(lower)) return string.Empty;
            sb.Append(lower);
        }
        return sb.ToString();
    }

    private static bool IsValidHanSegment(string? text)
    {
        if (string.IsNullOrEmpty(text) || text.Length is < 1 or > 4) return false;
        foreach (var ch in text)
        {
            if (ch is < '\u4E00' or > '\u9FFF') return false;
        }
        return true;
    }

    private static bool IsAlignedSegment(string cleanCode, string text)
    {
        if (string.IsNullOrEmpty(cleanCode)) return false;
        if (text.Length == 1)
            return PinyinDetector.IsSyllable(cleanCode);
        return PersonalPinyinIndex.Align(cleanCode, text) != null;
    }

    private void PruneLocked(double now)
    {
        if (stored.Count <= MaxStoredChains) return;
        var kept = stored
            .OrderByDescending(kv =>
            {
                var elapsed = Math.Max(0.0, now - kv.Value.UpdatedAt);
                return kv.Value.Count * Math.Pow(0.5, elapsed / HalfLifeSeconds);
            })
            .ThenByDescending(kv => kv.Value.UpdatedAt)
            .Take(MaxStoredChains)
            .ToDictionary(kv => kv.Key, kv => kv.Value, StringComparer.Ordinal);
        stored = kept;
    }

    private void LoadLocked()
    {
        stored = new Dictionary<string, StoredPhrase>(StringComparer.Ordinal);
        try
        {
            if (!File.Exists(storagePath)) return;
            var json = File.ReadAllText(storagePath, Encoding.UTF8);
            var parsed = JsonSerializer.Deserialize<Dictionary<string, StoredPhrase>>(json);
            if (parsed != null)
                stored = new Dictionary<string, StoredPhrase>(parsed, StringComparer.Ordinal);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            stored = new Dictionary<string, StoredPhrase>(StringComparer.Ordinal);
        }
    }

    private void SaveLocked()
    {
        try
        {
            var dir = Path.GetDirectoryName(storagePath);
            if (!string.IsNullOrEmpty(dir))
                Directory.CreateDirectory(dir);
            var tmp = storagePath + ".tmp";
            var bytes = JsonSerializer.SerializeToUtf8Bytes(stored);
            File.WriteAllBytes(tmp, bytes);
            File.Move(tmp, storagePath, overwrite: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }
}

internal sealed record MisselectionSignal(
    string Code,
    string WrongText,
    string RightText,
    int WrongRank,
    string PrevText);

internal sealed class MisselectionTracker
{
    private const double BackspaceWindowSeconds = 6.0;
    private const double RetypeWindowSeconds = 10.0;

    private sealed class TrackedCommit
    {
        public required string Code { get; init; }
        public required string Text { get; init; }
        public required int Rank { get; init; }
        public required string PrevText { get; init; }
        public required double Timestamp { get; init; }
        public required int CharCount { get; init; }
        public double LastActivityAt { get; set; }
        public int DeletedCount { get; set; }
        public double? FullyDeletedAt { get; set; }
    }

    private readonly object gate = new();
    private TrackedCommit? tracked;

    internal void RecordCommit(string code, string text, int rank, string prevText, double? nowSeconds = null)
    {
        var compactCode = CompactCode(code);
        var now = nowSeconds ?? NowSeconds();
        lock (gate)
        {
            if (string.IsNullOrEmpty(compactCode) || string.IsNullOrEmpty(text))
            {
                tracked = null;
                return;
            }

            tracked = new TrackedCommit
            {
                Code = compactCode,
                Text = text,
                Rank = rank,
                PrevText = prevText ?? string.Empty,
                Timestamp = now,
                LastActivityAt = now,
                CharCount = text.Length,
                DeletedCount = 0,
                FullyDeletedAt = null,
            };
        }
    }

    internal void RecordBackspace(int deletedCount = 1, double? nowSeconds = null)
    {
        if (deletedCount <= 0) return;
        var now = nowSeconds ?? NowSeconds();
        lock (gate)
        {
            if (tracked == null) return;
            if (tracked.FullyDeletedAt != null) return;

            if (now - tracked.LastActivityAt > BackspaceWindowSeconds)
            {
                tracked = null;
                return;
            }

            tracked.DeletedCount += deletedCount;
            tracked.LastActivityAt = now;
            if (tracked.DeletedCount >= tracked.CharCount)
                tracked.FullyDeletedAt = now;
        }
    }

    internal MisselectionSignal? ConsumeCorrectionIfMatched(string code, string rightText, double? nowSeconds = null)
    {
        var compactCode = CompactCode(code);
        var now = nowSeconds ?? NowSeconds();
        lock (gate)
        {
            if (tracked == null || tracked.FullyDeletedAt == null)
                return null;

            if (now - tracked.FullyDeletedAt.Value > RetypeWindowSeconds)
            {
                tracked = null;
                return null;
            }

            if (!string.Equals(compactCode, tracked.Code, StringComparison.Ordinal) ||
                string.IsNullOrEmpty(rightText) ||
                string.Equals(rightText, tracked.Text, StringComparison.Ordinal))
            {
                return null;
            }

            var signal = new MisselectionSignal(
                tracked.Code,
                tracked.Text,
                rightText,
                tracked.Rank,
                tracked.PrevText);
            tracked = null;
            return signal;
        }
    }

    internal void Reset()
    {
        lock (gate)
        {
            tracked = null;
        }
    }

    private static double NowSeconds() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;

    private static string CompactCode(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return string.Empty;
        var sb = new StringBuilder(raw.Length);
        foreach (var ch in raw)
        {
            if (ch is ' ' or '\'' or '\t' or '\r' or '\n') continue;
            sb.Append(char.ToLowerInvariant(ch));
        }
        return sb.ToString();
    }
}

internal static class MixedInputHelper
{
    internal static bool IsPureASCII(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        foreach (var ch in text)
        {
            if (ch > 0x7F) return false;
        }
        return true;
    }

    internal static bool IsShortASCIIGuarded(string? code, string? text)
    {
        if (!IsPureASCII(text)) return false;
        if (string.IsNullOrWhiteSpace(code)) return true;
        int compactLength = 0;
        foreach (var ch in code)
        {
            if (ch is ' ' or '\'' or '\t' or '\r' or '\n') continue;
            compactLength++;
        }
        return compactLength <= 3;
    }

    internal static bool IsValidPersonalTerm(string? text)
    {
        if (string.IsNullOrWhiteSpace(text)) return false;
        if (text.Length is < 1 or > 24) return false;

        bool hasCjk = false;
        bool hasAsciiLetter = false;
        foreach (var ch in text)
        {
            if (ch is '\t' or '\r' or '\n') return false;
            if (ch is >= '\u4E00' and <= '\u9FFF')
            {
                hasCjk = true;
                continue;
            }
            if (char.IsAsciiLetter(ch))
            {
                hasAsciiLetter = true;
                continue;
            }
            if (char.IsAsciiDigit(ch) || ch is ' ' or '-' or '_' or '.' or '+' or '#')
                continue;
            return false;
        }

        return hasCjk || hasAsciiLetter;
    }

    internal static bool HasDeliberateMixedCase(string? raw)
    {
        if (string.IsNullOrEmpty(raw)) return false;
        bool hasUpper = false;
        bool hasLower = false;
        foreach (var ch in raw)
        {
            if (char.IsAsciiLetterUpper(ch)) hasUpper = true;
            else if (char.IsAsciiLetterLower(ch)) hasLower = true;
            if (hasUpper && hasLower) return true;
        }
        return false;
    }

    internal static List<(string Text, bool IsUppercaseRun)> SplitMixedSegments(string? raw)
    {
        var result = new List<(string Text, bool IsUppercaseRun)>();
        if (string.IsNullOrEmpty(raw)) return result;

        int start = 0;
        bool currentUpper = char.IsAsciiLetterUpper(raw[0]);
        for (int i = 1; i < raw.Length; i++)
        {
            bool isUpper = char.IsAsciiLetterUpper(raw[i]);
            if (isUpper != currentUpper)
            {
                result.Add((raw[start..i], currentUpper));
                start = i;
                currentUpper = isUpper;
            }
        }
        result.Add((raw[start..], currentUpper));
        return result;
    }
}
