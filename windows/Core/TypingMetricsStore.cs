using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TypeFlow.Core;

internal enum InputModeBucket
{
    Full,
    Initials,
    Mixed,
}

internal sealed class ModeMetrics
{
    public long Commits { get; set; }
    public long Top1Hits { get; set; }
    public long Page1Hits { get; set; }
    public long ManualReselections { get; set; }
    public long SavedKeystrokes { get; set; }

    internal ModeMetrics Clone() => new()
    {
        Commits = Commits,
        Top1Hits = Top1Hits,
        Page1Hits = Page1Hits,
        ManualReselections = ManualReselections,
        SavedKeystrokes = SavedKeystrokes,
    };
}

internal sealed record TypingMetricsSnapshot(
    long TotalCommits,
    double Top1HitRate,
    double Page1HitRate,
    double ManualReselectionRate,
    long QuickDeleteRetypes,
    double QuickDeleteRetypeRate,
    double QuickDeletePerThousand,
    double InitialsRecallRate,
    double Top1StabilityRate,
    double MislearningRate,
    double LatencyP50Ms,
    double LatencyP95Ms,
    long SavedKeystrokes,
    Dictionary<InputModeBucket, ModeMetrics> ByMode);

internal sealed class TypingMetricsStore
{
    private const int LatencyRingCapacity = 200;
    private const int StabilityCacheCapacity = 512;

    private sealed class PersistedCounters
    {
        public long TotalCommits { get; set; }
        public long Top1Hits { get; set; }
        public long Page1Hits { get; set; }
        public long ManualReselections { get; set; }
        public long QuickDeleteRetypes { get; set; }
        public long InitialsQueries { get; set; }
        public long InitialsRecalls { get; set; }
        public long StabilityChecks { get; set; }
        public long StabilityChanges { get; set; }
        public long LearnedCommits { get; set; }
        public long LearnedCorrectionsOrBlocks { get; set; }
        public long SavedKeystrokes { get; set; }
        public Dictionary<string, ModeMetrics> ByMode { get; set; } = new(StringComparer.Ordinal);
    }

    public static TypingMetricsStore Shared { get; } = new();

    private readonly object gate = new();
    private string storagePath;
    private PersistedCounters counters = CreateEmptyCounters();

    private readonly double[] latencyRing = new double[LatencyRingCapacity];
    private int latencyWriteIndex;
    private int latencyCount;

    // Strictly in-memory only; never persisted to disk.
    private readonly Dictionary<string, string> stabilityTop1Hashes = new(StringComparer.Ordinal);
    private readonly Queue<string> stabilityKeyOrder = new();

    internal TypingMetricsStore()
        : this(ScopePath("default"))
    {
    }

    internal TypingMetricsStore(string storagePath)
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
            ResetInMemoryLocked();
            LoadLocked();
        }
    }

    internal static InputModeBucket ClassifyMode(string? code, string? text)
    {
        if (MixedInputHelper.HasDeliberateMixedCase(code) || ContainsAsciiLetter(text))
            return InputModeBucket.Mixed;

        var compact = CompactLowerLetters(code);
        if (compact.Length >= 2 && IsPureHan(text) && text!.Length >= 2)
        {
            if (compact.Length == text.Length)
                return InputModeBucket.Initials;
            if (compact.Length < text.Length * 2 && PersonalPinyinIndex.Align(compact, text) == null)
                return InputModeBucket.Initials;
        }

        return InputModeBucket.Full;
    }

    internal void RecordCommit(
        string code,
        string text,
        int rank,
        bool wasRecalled = false,
        bool wasLearned = false,
        int savedKeystrokes = 0)
    {
        var bucket = ClassifyMode(code, text);
        var saved = Math.Max(0, savedKeystrokes);

        lock (gate)
        {
            counters.TotalCommits++;
            if (rank == 0) counters.Top1Hits++;
            if (rank >= 0 && rank < 5) counters.Page1Hits++;
            if (rank > 0) counters.ManualReselections++;
            if (wasLearned) counters.LearnedCommits++;
            counters.SavedKeystrokes += saved;

            var mode = GetOrCreateModeLocked(bucket);
            mode.Commits++;
            if (rank == 0) mode.Top1Hits++;
            if (rank >= 0 && rank < 5) mode.Page1Hits++;
            if (rank > 0) mode.ManualReselections++;
            mode.SavedKeystrokes += saved;

            _ = wasRecalled;
            SaveLocked();
        }
    }

    internal void RecordCandidateGeneration(
        string code,
        string prevText,
        string top1,
        double latencyMs,
        bool hadInitialsRecall = false)
    {
        var isInitials = hadInitialsRecall || ClassifyMode(code, top1) == InputModeBucket.Initials;
        var contextHash = Sha256Hex((code ?? string.Empty) + "\0" + (prevText ?? string.Empty));
        var top1Hash = Sha256Hex(top1 ?? string.Empty);

        lock (gate)
        {
            if (latencyMs >= 0 && !double.IsNaN(latencyMs) && !double.IsInfinity(latencyMs))
            {
                latencyRing[latencyWriteIndex] = latencyMs;
                latencyWriteIndex = (latencyWriteIndex + 1) % LatencyRingCapacity;
                if (latencyCount < LatencyRingCapacity)
                    latencyCount++;
            }

            if (stabilityTop1Hashes.TryGetValue(contextHash, out var previousHash))
            {
                counters.StabilityChecks++;
                if (!string.Equals(previousHash, top1Hash, StringComparison.Ordinal))
                {
                    counters.StabilityChanges++;
                    stabilityTop1Hashes[contextHash] = top1Hash;
                }
            }
            else
            {
                if (stabilityTop1Hashes.Count >= StabilityCacheCapacity && stabilityKeyOrder.Count > 0)
                {
                    var oldest = stabilityKeyOrder.Dequeue();
                    stabilityTop1Hashes.Remove(oldest);
                }
                stabilityTop1Hashes[contextHash] = top1Hash;
                stabilityKeyOrder.Enqueue(contextHash);
            }

            if (isInitials)
            {
                counters.InitialsQueries++;
                if (hadInitialsRecall)
                    counters.InitialsRecalls++;
            }

            SaveLocked();
        }
    }

    internal void RecordQuickDeleteRetype(bool wasLearned = false)
    {
        lock (gate)
        {
            counters.QuickDeleteRetypes++;
            if (wasLearned)
                counters.LearnedCorrectionsOrBlocks++;
            SaveLocked();
        }
    }

    internal void RecordLearnedCorrectionOrBlock()
    {
        lock (gate)
        {
            counters.LearnedCorrectionsOrBlocks++;
            SaveLocked();
        }
    }

    internal TypingMetricsSnapshot Snapshot()
    {
        lock (gate)
        {
            var total = counters.TotalCommits;
            var top1Rate = total > 0 ? (double)counters.Top1Hits / total : 0.0;
            var page1Rate = total > 0 ? (double)counters.Page1Hits / total : 0.0;
            var reselectRate = total > 0 ? (double)counters.ManualReselections / total : 0.0;
            var qdrRate = total > 0 ? (double)counters.QuickDeleteRetypes / total : 0.0;
            var qdrPerThousand = total > 0 ? (double)counters.QuickDeleteRetypes * 1000.0 / total : 0.0;
            var initialsRate = counters.InitialsQueries > 0
                ? (double)counters.InitialsRecalls / counters.InitialsQueries
                : 0.0;
            var stabilityRate = counters.StabilityChecks > 0
                ? 1.0 - (double)counters.StabilityChanges / counters.StabilityChecks
                : 1.0;
            var mislearningRate = counters.LearnedCommits > 0
                ? (double)counters.LearnedCorrectionsOrBlocks / counters.LearnedCommits
                : 0.0;

            var (p50, p95) = ComputeLatencyPercentilesLocked();

            var byMode = new Dictionary<InputModeBucket, ModeMetrics>
            {
                [InputModeBucket.Full] = GetOrCreateModeLocked(InputModeBucket.Full).Clone(),
                [InputModeBucket.Initials] = GetOrCreateModeLocked(InputModeBucket.Initials).Clone(),
                [InputModeBucket.Mixed] = GetOrCreateModeLocked(InputModeBucket.Mixed).Clone(),
            };

            return new TypingMetricsSnapshot(
                TotalCommits: total,
                Top1HitRate: top1Rate,
                Page1HitRate: page1Rate,
                ManualReselectionRate: reselectRate,
                QuickDeleteRetypes: counters.QuickDeleteRetypes,
                QuickDeleteRetypeRate: qdrRate,
                QuickDeletePerThousand: qdrPerThousand,
                InitialsRecallRate: initialsRate,
                Top1StabilityRate: stabilityRate,
                MislearningRate: mislearningRate,
                LatencyP50Ms: p50,
                LatencyP95Ms: p95,
                SavedKeystrokes: counters.SavedKeystrokes,
                ByMode: byMode);
        }
    }

    internal void Reset()
    {
        lock (gate)
        {
            counters = CreateEmptyCounters();
            ResetInMemoryLocked();
            SaveLocked();
        }
    }

    private (double P50, double P95) ComputeLatencyPercentilesLocked()
    {
        if (latencyCount == 0) return (0.0, 0.0);
        var samples = new double[latencyCount];
        Array.Copy(latencyRing, 0, samples, 0, latencyCount);
        Array.Sort(samples);
        return (Percentile(samples, 0.50), Percentile(samples, 0.95));
    }

    private static double Percentile(double[] sorted, double p)
    {
        if (sorted.Length == 0) return 0.0;
        var index = (int)Math.Ceiling(p * sorted.Length) - 1;
        index = Math.Clamp(index, 0, sorted.Length - 1);
        return sorted[index];
    }

    private ModeMetrics GetOrCreateModeLocked(InputModeBucket bucket)
    {
        var key = bucket.ToString();
        if (!counters.ByMode.TryGetValue(key, out var mode))
        {
            mode = new ModeMetrics();
            counters.ByMode[key] = mode;
        }
        return mode;
    }

    private void ResetInMemoryLocked()
    {
        Array.Clear(latencyRing, 0, latencyRing.Length);
        latencyWriteIndex = 0;
        latencyCount = 0;
        stabilityTop1Hashes.Clear();
        stabilityKeyOrder.Clear();
    }

    private static PersistedCounters CreateEmptyCounters() => new()
    {
        ByMode = new Dictionary<string, ModeMetrics>(StringComparer.Ordinal)
        {
            [nameof(InputModeBucket.Full)] = new ModeMetrics(),
            [nameof(InputModeBucket.Initials)] = new ModeMetrics(),
            [nameof(InputModeBucket.Mixed)] = new ModeMetrics(),
        },
    };

    private static string ScopePath(string scope) =>
        Path.Combine(LearningSyncManager.Root, "learning", scope, "metrics.json");

    private static string Sha256Hex(string input) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(input)));

    private static bool ContainsAsciiLetter(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        foreach (var ch in text)
        {
            if (char.IsAsciiLetter(ch)) return true;
        }
        return false;
    }

    private static bool IsPureHan(string? text)
    {
        if (string.IsNullOrEmpty(text)) return false;
        foreach (var ch in text)
        {
            if (ch is < '\u4E00' or > '\u9FFF') return false;
        }
        return true;
    }

    private static string CompactLowerLetters(string? raw)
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

    private void LoadLocked()
    {
        counters = CreateEmptyCounters();
        try
        {
            if (!File.Exists(storagePath)) return;
            var json = File.ReadAllText(storagePath, Encoding.UTF8);
            var parsed = JsonSerializer.Deserialize<PersistedCounters>(json);
            if (parsed != null)
            {
                parsed.ByMode ??= new Dictionary<string, ModeMetrics>(StringComparer.Ordinal);
                counters = parsed;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            counters = CreateEmptyCounters();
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
            var bytes = JsonSerializer.SerializeToUtf8Bytes(counters);
            File.WriteAllBytes(tmp, bytes);
            File.Move(tmp, storagePath, overwrite: true);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }
}
