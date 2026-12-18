using System.IO;

namespace TypeFlow.Core;

internal sealed class EnglishInput
{
    // Keep common completions useful while Rime data is loading or unavailable.
    private const string Common = "hello world help helpful welcome the and that this there their then they these those " +
        "you your have how are can could would will with what when where which who why about after again also always " +
        "because before better between change check come computer complete create day different does down each email " +
        "English example first find for from get give good great happy here home hope input into just know language " +
        "like look love make many more most much need never new next now only other our out over people please " +
        "project really right same see send should some something start system take test text thank thanks time " +
        "today tomorrow type TypeFlow use very want way well work write yes yesterday";

    private volatile string[] words = Common.Split(' ');
    private string raw = "";
    private bool capitalize;

    internal void Load(string path)
    {
        try
        {
            var entries = File.ReadLines(path).SkipWhile(line => line.Trim() != "...").Skip(1)
                .Select(line => line.Split('\t', 2)[0])
                .Where(word => word.Length is >= 2 and <= 48 && word.All(char.IsAsciiLetter));
            words = Common.Split(' ').Concat(entries).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
    }

    internal void Clear() => raw = "";
    internal string Raw => raw;
    internal string Text => capitalize && raw.Length > 0 ? char.ToUpperInvariant(raw[0]) + raw[1..] : raw;

    internal void Type(char letter, bool sentenceStart)
    {
        if (raw.Length == 0) capitalize = sentenceStart;
        raw += letter;
    }

    internal void Backspace()
    {
        if (raw.Length > 0) raw = raw[..^1];
    }

    internal string[] Candidates()
    {
        string prefix = Text;
        var result = new List<string> { prefix };
        if (raw != prefix) result.Add(raw);
        if (raw.Length is < 2 or >= 48) return result.ToArray();
        bool upper = raw.All(char.IsAsciiLetterUpper);
        foreach (var word in words)
        {
            if (word.Length <= raw.Length || !word.StartsWith(raw, StringComparison.OrdinalIgnoreCase)) continue;
            result.Add(upper ? word.ToUpperInvariant() : prefix + word[raw.Length..]);
            if (result.Count == 9) break;
        }
        return result.ToArray();
    }
}
