using System.Globalization;

namespace TypeFlow.Core;

internal static class OfflineTools
{
    internal static string? Calendar(string code, DateTime now) => code switch
    {
        "rq" => now.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture),
        "sj" => now.ToString("HH:mm", CultureInfo.InvariantCulture),
        "xq" => "星期" + "日一二三四五六"[(int)now.DayOfWeek],
        _ => null
    };

    internal static string? Calculate(string expression)
    {
        int pos = 0;
        bool Number(out double value)
        {
            int start = pos;
            if (pos < expression.Length && expression[pos] == '-') pos++;
            while (pos < expression.Length && (char.IsAsciiDigit(expression[pos]) || expression[pos] == '.')) pos++;
            return double.TryParse(expression.AsSpan(start, pos - start),
                NumberStyles.AllowDecimalPoint | NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out value);
        }
        bool Product(out double value)
        {
            if (!Number(out value)) return false;
            while (pos < expression.Length && expression[pos] is '*' or '/')
            {
                char op = expression[pos++];
                if (!Number(out var next)) return false;
                value = op == '*' ? value * next : value / next;
            }
            return true;
        }
        if (!Product(out var result)) return null;
        while (pos < expression.Length)
        {
            char op = expression[pos++];
            if (op is not ('+' or '-') || !Product(out var next)) return null;
            result += op == '+' ? next : -next;
        }
        return double.IsFinite(result) ? result.ToString("G12", CultureInfo.InvariantCulture) : null;
    }

    internal static bool UseAscii(char key, bool programmer, bool afterDigit) =>
        programmer || afterDigit && key is '.' or ':' or ',';

    internal static (string Text, string Code) Trim(string text, string preedit, bool tail)
    {
        var offsets = StringInfo.ParseCombiningCharacters(text);
        if (offsets.Length == 0) return ("", "");
        var syllables = preedit.Split([' ', '\''], StringSplitOptions.RemoveEmptyEntries);
        if (syllables.Length == 1 && offsets.Length > 1 && PinyinDetector.TrySegmentSyllables(syllables[0], out var inferred))
            syllables = inferred.ToArray();
        string code = syllables.Length == offsets.Length ? syllables[tail ? ^1 : 0] : "";
        return (tail ? text[offsets[^1]..] : StringInfo.GetNextTextElement(text), code);
    }
}
