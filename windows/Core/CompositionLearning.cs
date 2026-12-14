namespace TypeFlow.Core;

internal sealed record LocalPreference(string Code, string Word, int Rank, string Previous = "",
    string Top1 = "", string PrevContext = "", string Category = "");
internal sealed record LearningSignal(object Event, LocalPreference Preference);
internal sealed record ConfirmedWord(string Code, string Word, int Rank, string Previous, string? Edge, string Original,
    string Top1 = "", string PrevContext = "", string Category = "")
{
    internal LearningSignal? Signal()
    {
        var code = LearningPolicy.Compact(Code);
        if (!LearningPolicy.ValidCode(code) || !LearningPolicy.ShortWord(Word)) return null;
        if (Edge == null)
            return new(new { type = "commit", code, text = Word, rank = Rank, prev_text = Previous,
                top1 = Top1, prev_context = PrevContext },
                new(code, Word, Rank, Previous, Top1, PrevContext, Category));
        if (!LearningPolicy.ShortWord(Original) || Original.Length <= Word.Length ||
            !(Edge == "last" ? Original.EndsWith(Word, StringComparison.Ordinal) : Original.StartsWith(Word, StringComparison.Ordinal)))
            return null;
        var syllables = CompositionLearning.Align(Code, Original.Length);
        if (syllables == null) return null;
        var keptCode = string.Concat(Edge == "last" ? syllables[^Word.Length..] : syllables[..Word.Length]);
        return new(new { type = "trim_commit", original_code = Code, original_text = Original,
            kept_text = Word, edge = Edge, deleted_count = Original.Length - Word.Length, rank = Rank },
            new(keptCode, Word, 2));
    }
}

// Only the current composition owns these transient drafts. Extract a short,
// aligned mistake after a successful edit. Never serialize the draft list.
internal sealed class CompositionLearning
{
    private readonly List<string> drafts = [];
    private bool deleting;
    private long expires;

    internal static int DisplayRank(int page, int pageSize, int index) => page * pageSize + index + 1;
    internal void Clear() { drafts.Clear(); deleting = false; expires = 0; }

    internal void Observe(int key, string preedit, long now)
    {
        if (now > expires) Clear();
        if (key == 0xff08 && !deleting)
        {
            var code = LearningPolicy.Compact(preedit);
            if (LearningPolicy.ValidCode(code) && code.Length >= 3)
            {
                if (drafts.Count == 3) drafts.RemoveAt(0);
                drafts.Add(code);
                expires = now + 15000;
            }
        }
        deleting = key == 0xff08;
    }

    internal static string[]? Align(string preedit, int length)
    {
        var code = LearningPolicy.Compact(preedit);
        if (!LearningPolicy.ValidCode(code)) return null;
        var parts = preedit.ToLowerInvariant().Split([' ', '\''], StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == length && parts.All(s => PinyinDetector.TrySegmentSyllables(s, out var p) && p.Count == 1))
            return parts;
        return PinyinDetector.TrySegmentSyllables(code, out var inferred) && inferred.Count == length ? inferred.ToArray() : null;
    }

    internal LearningSignal[] Finish(string preedit, string word, long now)
    {
        try
        {
            if (now > expires || drafts.Count == 0 || word.Length > 32 ||
                !word.All(ch => ch is >= '\u4e00' and <= '\u9fff') || Align(preedit, word.Length) is not { } parts)
                return [];
            var signals = new Dictionary<(string, string), LearningSignal>();
            foreach (var wrong in drafts)
            {
                // A correction can precede more typing. Match an aligned prefix,
                // then discard all syllables outside the changed span.
                var right = string.Concat(parts);
                if (right.StartsWith(wrong, StringComparison.Ordinal)) continue;
                for (int end = parts.Length; end > 0; end--)
                {
                    right = string.Concat(parts[..end]);
                    if (!Nearby(wrong, right, out int at)) continue;
                    int start = 0, offset = 0;
                    while (start + 1 < end && offset + parts[start].Length <= at)
                        offset += parts[start++].Length;
                    int stop = start + 1;
                    int limit = offset + parts[start].Length;
                    if (stop < end && (at + 1 >= limit || limit - offset < 3)) limit += parts[stop++].Length;
                    if ((limit - offset < 3 || limit - offset + wrong.Length - right.Length < 3) && start > 0)
                        offset -= parts[--start].Length;
                    var final = right[offset..limit];
                    var abandoned = wrong[offset..(limit + wrong.Length - right.Length)];
                    var text = word[start..stop];
                    if (!Nearby(abandoned, final, out _)) continue;
                    signals[(abandoned, final)] = new(new { type = "retype", abandoned_code = abandoned,
                        final_code = final, final_text = text }, new(abandoned, text, 2));
                    break;
                }
            }
            return signals.Values.ToArray();
        }
        finally { Clear(); }
    }

    private static bool Nearby(string wrong, string right, out int at)
    {
        at = 0;
        if (wrong.Length < 3 || right.Length < 3 || Math.Abs(wrong.Length - right.Length) > 1 || wrong == right) return false;
        while (at < Math.Min(wrong.Length, right.Length) && wrong[at] == right[at]) ++at;
        if (wrong.Length < right.Length) return wrong[at..] == right[(at + 1)..];
        if (wrong.Length > right.Length)
            return wrong[(at + 1)..] == right[at..] && (at > 0 && Adjacent(wrong[at], wrong[at - 1]) ||
                at + 1 < wrong.Length && Adjacent(wrong[at], wrong[at + 1]));
        return wrong[(at + 1)..] == right[(at + 1)..] && Adjacent(wrong[at], right[at]) ||
            at + 1 < wrong.Length && wrong[at] == right[at + 1] && wrong[at + 1] == right[at] &&
            wrong[(at + 2)..] == right[(at + 2)..];
    }

    private static bool Adjacent(char a, char b)
    {
        const string keys = "qwertyuiopasdfghjkl zxcvbnm";
        int x = keys.IndexOf(a), y = keys.IndexOf(b);
        static double Column(int key) => key % 10 + ((key / 10) switch { 1 => .25, 2 => .75, _ => 0d });
        return Math.Pow(x / 10 - y / 10, 2) + Math.Pow(Column(x) - Column(y), 2) <= 1.35 * 1.35;
    }
}
