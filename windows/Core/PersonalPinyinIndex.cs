namespace TypeFlow.Core;

// Derived, in-memory only. Store one path per full reading, never all 2^n abbreviations.
internal sealed class PersonalPinyinIndex
{
    private sealed class Node
    {
        internal readonly Dictionary<string, Node> Children = [];
        internal readonly HashSet<string> Words = [];
    }

    private sealed record Reading(string Code, string[]? Parts)
    {
        internal double Weight;
        internal Reading? Parent;

        internal bool Matches(string input)
        {
            if (Parts == null || input.Length < Parts.Length || input.Length > Code.Length) return false;
            // Bit i means the first i letters matched. A syllable consumes one initial or its entirety.
            ulong positions = 1;
            foreach (var part in Parts)
            {
                ulong next = 0;
                while (positions != 0)
                {
                    int i = System.Numerics.BitOperations.TrailingZeroCount(positions);
                    positions &= positions - 1;
                    if (i >= input.Length || input[i] != part[0]) continue;
                    next |= 1UL << (i + 1);
                    if (input.AsSpan(i).StartsWith(part, StringComparison.Ordinal))
                        next |= 1UL << (i + part.Length);
                }
                positions = next;
            }
            return (positions & (1UL << input.Length)) != 0;
        }
    }

    private readonly Node root = new();
    private readonly Dictionary<string, HashSet<string>> exact = [];
    private readonly Dictionary<string, Dictionary<string, Reading>> byWord = [];

    internal static string[]? Align(string code, string word)
    {
        if (word.Length is < 2 or > 6 || !word.All(c => c is >= '一' and <= '鿿') ||
            code.Length <= word.Length || code.Length > 6 * word.Length || !code.All(char.IsAsciiLetterLower))
            return null;
        if (!PinyinDetector.TrySegmentSyllables(code, out var parts)) return null;
        if (parts.Count == word.Length) return parts.ToArray();
        if (parts.Count > word.Length) return null;

        // xian can be one syllable or xi + an. Don't pad a mismatch by splitting hao into ha + o.
        var starts = new int[word.Length + 1, code.Length + 1];
        for (int count = 1; count <= word.Length; count++)
        for (int i = 0; i < code.Length; i++)
        {
            if (count == 1 ? i != 0 : starts[count - 1, i] == 0) continue;
            for (int end = i + 2; end <= Math.Min(i + 6, code.Length); end++)
                if (PinyinDetector.IsSyllable(code[i..end])) starts[count, end] = i + 1;
        }
        int cursor = code.Length;
        if (starts[word.Length, cursor] == 0) return null;
        var result = new string[word.Length];
        for (int count = word.Length; count > 0; count--)
        {
            int start = starts[count, cursor] - 1;
            result[count - 1] = code[start..cursor];
            cursor = start;
        }
        return result;
    }

    internal void Add(string code, string word, double weight)
    {
        if (weight <= 0) return;
        if (!byWord.TryGetValue(word, out var readings)) byWord[word] = readings = [];
        if (readings.TryGetValue(code, out var old)) { old.Weight = weight; return; }
        if (!exact.TryGetValue(code, out var words)) exact[code] = words = [];
        words.Add(word);
        var reading = new Reading(code, Align(code, word)) { Weight = weight };
        readings[code] = reading;
        if (reading.Parts != null)
        {
            var node = root;
            foreach (var part in reading.Parts)
            {
                if (!node.Children.TryGetValue(part, out var child)) node.Children[part] = child = new();
                node = child;
            }
            node.Words.Add(word);
        }
        // Re-evaluate after a new reading arrives. An ambiguous abbreviation remains exact-only.
        foreach (var alias in readings.Values)
        {
            if (alias.Parts != null) continue;
            alias.Parent = null;
            foreach (var full in readings.Values)
            {
                if (!full.Matches(alias.Code)) continue;
                if (alias.Parent != null) { alias.Parent = null; break; }
                alias.Parent = full;
            }
        }
    }

    internal double Score(string code, string word, Func<string, bool>? allowed)
    {
        if (!byWord.TryGetValue(word, out var readings)) return 0;
        double best = 0;
        foreach (var source in readings.Values)
        {
            if (source.Weight <= best || allowed?.Invoke(source.Code) == false) continue;
            if (source.Code == code || source.Matches(code) ||
                source.Parent is { } full && full.Matches(code) && allowed?.Invoke(full.Code) != false)
                best = source.Weight;
        }
        return best;
    }

    internal HashSet<string> Candidates(string code)
    {
        var words = exact.TryGetValue(code, out var matches) ? new HashSet<string>(matches) : [];
        if (code.Length is < 2 or > 36) return words;
        var seen = new HashSet<(Node, int)>();
        void Walk(Node node, int offset)
        {
            if (!seen.Add((node, offset))) return;
            if (offset == code.Length) { words.UnionWith(node.Words); return; }
            foreach (var (part, child) in node.Children)
            {
                if (part[0] != code[offset]) continue;
                Walk(child, offset + 1);
                if (part.Length > 1 && code.AsSpan(offset).StartsWith(part, StringComparison.Ordinal))
                    Walk(child, offset + part.Length);
            }
        }
        Walk(root, 0);
        return words;
    }
}
