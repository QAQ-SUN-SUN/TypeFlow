namespace TypeFlow.Core;

/// <summary>Short-lived, local hints. Stores categories only, never application names or documents.</summary>
internal sealed class SessionPreferences
{
    private readonly record struct Choice(string Word, string Code, int Streak);
    private readonly Dictionary<(string Category, string Key), Choice> words = [];
    private readonly Dictionary<(string Category, string Key), Choice> pairs = [];
    private const int Capacity = 512;

    private static string Compact(string code) => code.Replace(" ", "").Replace("'", "");
    private static bool Han(string text) => text.Length is > 0 and <= 6 && text.All(c => c is >= '一' and <= '鿿');

    internal void Clear()
    {
        words.Clear();
        pairs.Clear();
    }

    // Call only after the same privacy and commit checks used by local ranking.
    internal void Record(string category, string code, string word, string previous)
    {
        code = Compact(code);
        if (!Han(word) || code.Length is < 2 or > 32 || !code.All(char.IsAsciiLetterLower)) return;
        void Remember(Dictionary<(string, string), Choice> table, string key)
        {
            if (table.Count >= Capacity && !table.ContainsKey((category, key))) table.Clear();
            table.TryGetValue((category, key), out var last);
            int streak = last.Word == word && last.Code == code ? Math.Min(4, last.Streak + 1) : 1;
            table[(category, key)] = new(word, code, streak);
        }
        Remember(words, code);
        if (Han(previous)) Remember(pairs, previous);
    }

    internal double Boost(string category, string code, string word) =>
        words.TryGetValue((category, Compact(code)), out var choice) && choice.Word == word && choice.Streak >= 2
            ? choice.Streak * 0.6 : 0;

    internal string? NextWord(string category, string previous) =>
        pairs.TryGetValue((category, previous), out var choice) ? choice.Word : null;

    internal (string Word, string Code)? Complete(string category, string previous, string prefix)
    {
        prefix = Compact(prefix);
        if (prefix.Length >= 2 && pairs.TryGetValue((category, previous), out var choice) &&
            choice.Streak >= 2 && choice.Code.Length > prefix.Length &&
            choice.Code.StartsWith(prefix, StringComparison.Ordinal)) return (choice.Word, choice.Code);
        return null;
    }
}
