using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

internal static class LearningPolicy
{
    internal static bool SameHost(TypeFlowConfig a, TypeFlowConfig b) =>
        a.HostUrl.TrimEnd('/') == b.HostUrl.TrimEnd('/') && a.AccessToken == b.AccessToken;

    private static string[] Entries(string? list) =>
        (list ?? "").Split([',', '，', ';', '；', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

    internal static bool AllowsApp(TypeFlowConfig c, string? process) =>
        !string.IsNullOrWhiteSpace(process) &&
        !WindowsAppCategory.IsDevelopmentApp(process, string.Join(",", Entries(c.NoLearningApps)));

    internal static string Compact(string code) => code.Replace(" ", "").Replace("'", "").ToLowerInvariant();

    internal static bool AllowsText(TypeFlowConfig c, params string[] fields)
    {
        var terms = Entries(c.NoLearningTerms);
        return fields.All(field => !LocalPrivacyGate.IsSensitive(field) && !terms.Any(term =>
            field.Contains(term, StringComparison.OrdinalIgnoreCase) ||
            Compact(term).Length > 0 && Compact(field).Contains(Compact(term), StringComparison.Ordinal)));
    }

    internal static bool ValidCode(string code) => code.Length is > 0 and <= 32 && code.All(char.IsAsciiLetterLower);
    internal static bool ShortWord(string word) => word.Length is > 0 and <= 8 && word.All(ch => ch is >= '\u4e00' and <= '\u9fff');

    internal static object? AiCorrection(string outcome, int index, string original, string rejected, string accepted)
    {
        var code = Compact(original);
        return outcome == "accepted_other" && index > 0 && rejected.Length > 0 && accepted != rejected &&
            ValidCode(code) && accepted.Length is >= 2 and <= 8 &&
            accepted.All(ch => ch is >= '\u4e00' and <= '\u9fff' or '_' or '-' || char.IsAsciiLetterOrDigit(ch))
            ? new { type = "ai_fix", outcome, raw_code = code, accepted } : null;
    }

    internal static bool CanUpload(TypeFlowConfig c, JsonElement item)
    {
        if (!c.EnableLearningUpload || !item.TryGetProperty("type", out var kind) || kind.ValueKind != JsonValueKind.String)
            return false;
        var type = kind.GetString();
        if (string.IsNullOrWhiteSpace(type)) return false;
        if (type == "ai_fix")
        {
            if (!c.EnableAiFeedback || !item.TryGetProperty("outcome", out var outcome) ||
                outcome.GetString() != "accepted_other")
                return false;
        }
        else if (type == "misselect")
        {
            var code = item.TryGetProperty("code", out var cProp) && cProp.ValueKind == JsonValueKind.String
                ? Compact(cProp.GetString() ?? "") : "";
            var wrong = item.TryGetProperty("wrong_text", out var wProp) && wProp.ValueKind == JsonValueKind.String
                ? (wProp.GetString() ?? "").Trim() : "";
            var right = item.TryGetProperty("right_text", out var rProp) && rProp.ValueKind == JsonValueKind.String
                ? (rProp.GetString() ?? "").Trim() : "";
            if (!ValidCode(code) || wrong.Length == 0 || right.Length == 0 || wrong == right)
                return false;
        }
        else if (type == "explicit")
        {
            var op = item.TryGetProperty("op", out var opProp) && opProp.ValueKind == JsonValueKind.String
                ? (opProp.GetString() ?? "").Trim().ToLowerInvariant() : "";
            if (op is not ("pin" or "unpin" or "demote" or "reset" or "block_context" or "block" or "delete"))
                return false;
        }
        return AllowsText(c, LearningSyncManager.TextFields(item).ToArray());
    }
}
