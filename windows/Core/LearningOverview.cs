using System.Net.Http;
using System.Text.Json;

namespace TypeFlow.Core;

internal sealed record LearningItem(string Kind, string Text, string Code, string Previous, string Source,
    int? Count, double? Score, long Timestamp, long Expires, string Id,
    bool Pinned = false, bool Demoted = false)
{
    public string Detail => string.IsNullOrEmpty(Previous) ? Code : Previous + " → " + Text;
    public string Date => FormatTime(Expires > 0 ? Expires : Timestamp);
    public string StatusBadge => Pinned ? "置顶" : (Demoted ? "已降权" : "");
    public string Label => Source switch
    {
        "pinned" => "手动置顶", "demoted" => "已降权", "learned" or "ai_learned" => "AI 改选", "commit_learned" => "选词",
        "trim_learned" => "以词定字", "retype_learned" => "重打", "user" or "client_sync" => "手动添加",
        _ => Kind switch
        {
            "device" => "最近上报", "context" => "相邻搭配", "demoted" => "已降权",
            "blocked" => Code == "" ? "整词" : "指定读音", _ => Source
        }
    };
    public string ActionTitle => Kind switch
    {
        "blocked" => "解除屏蔽",
        "memory" when Id.Length > 0 => "删除记忆",
        "word" or "typo" or "entry" or "context" or "demoted" => Code.Length > 0 ? "屏蔽此编码" : "屏蔽整词",
        _ => ""
    };
    public string Confirmation => Kind switch
    {
        "blocked" => "仅允许重新学习，不恢复已删除的历史权重。",
        "memory" => "主机会删除这条 AI 记忆和对应的同步词条。",
        _ when Code.Length == 0 => "所有读音与相关搭配都会受影响。不想屏蔽整个词时请取消。",
        _ => $"只屏蔽编码「{Code}」和这个词的组合。"
    };
    private static string FormatTime(long seconds) => seconds is > 0 and <= 253402300799
        ? DateTimeOffset.FromUnixTimeSeconds(seconds).ToLocalTime().ToString("yyyy-MM-dd HH:mm") : "—";

    internal static IEnumerable<LearningItem> Parse(string json, string section)
    {
        using var doc = JsonDocument.Parse(json);
        if (!doc.RootElement.TryGetProperty(section, out var rows) || rows.ValueKind != JsonValueKind.Array)
            throw new JsonException("主机缺少学习数据字段");
        foreach (var item in ParseRows(rows, section))
            yield return item;
    }

    internal static IEnumerable<LearningItem> TryParse(string json, string section)
    {
        using var doc = JsonDocument.Parse(json);
        if (!doc.RootElement.TryGetProperty(section, out var rows) || rows.ValueKind != JsonValueKind.Array)
            yield break;
        foreach (var item in ParseRows(rows, section))
            yield return item;
    }

    private static List<LearningItem> ParseRows(JsonElement rows, string section)
    {
        var list = new List<LearningItem>();
        foreach (var row in rows.EnumerateArray())
        {
            string Field(string key) => row.TryGetProperty(key, out var val) ? val.ToString() : "";
            double? Number(string key) => row.TryGetProperty(key, out var n) && n.ValueKind == JsonValueKind.Number &&
                n.TryGetDouble(out var value) && double.IsFinite(value) ? value : null;
            bool Bool(string key) => row.TryGetProperty(key, out var b) && b.ValueKind == JsonValueKind.True;
            var kind = section switch
            {
                "devices" => "device", "entries" => "entry", "pinned" or "learned" => "memory", "demoted" => "demoted",
                _ => Field("kind")
            };
            string text = Field(kind switch { "device" => "id", "memory" or "entry" => "term", _ => "text" });
            if (string.IsNullOrWhiteSpace(text)) continue;
            var source = kind == "memory" ? section : Field("source");
            bool pinned = Bool("pinned") || section == "pinned" || string.Equals(source, "pinned", StringComparison.OrdinalIgnoreCase);
            bool demoted = Bool("demoted") || string.Equals(kind, "demoted", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(source, "demoted", StringComparison.OrdinalIgnoreCase);
            list.Add(new(kind, text, Field(kind is "entry" or "memory" ? "pinyin" : "code"),
                Field(kind == "memory" ? "wrong" : "previous"), source,
                (int?)(Number("count") ?? Number("hits")), Number("score") ?? Number("weight") ?? Number("penalty"),
                (long)(Number("last_ts") ?? Number("last_used") ?? Number("updated_at") ?? 0),
                (long)(Number("expires_at") ?? 0), Field("id"), pinned, demoted));
        }
        return list;
    }
}

public sealed partial class HostClient
{
    internal Task<string> ReadLearningCenter(TypeFlowConfig c, string kind, CancellationToken ct) =>
        LearningRequest(c, HttpMethod.Get, kind switch
        {
            "entry" => "/v1/lexicon/entries",
            "memory" => "/v1/memory",
            _ => "/v1/learning/overview"
        }, ct: ct);

    internal Task PinLearningItem(TypeFlowConfig c, LearningItem item) =>
        item.Kind == "memory" ? LearningRequest(c, HttpMethod.Post, "/v1/memory",
            () => new { promote_id = item.Id, pinyin = item.Code }, [item.Text, item.Code])
        : AddTerm(c, item.Text, item.Code, true);

    internal Task<bool> ControlLearningItemAsync(TypeFlowConfig c, string op, LearningItem item, CancellationToken ct = default) =>
        LearningSyncManager.Shared.ApplyControlAsync(c, op, item.Code, item.Text, item.Previous, ct);

    internal Task ChangeLearningItem(TypeFlowConfig c, LearningItem item) => item.Kind switch
    {
        "blocked" => LearningRequest(c, HttpMethod.Post, "/v1/learning/unblock",
            () => new { code = item.Code, text = item.Text }, [item.Code, item.Text]),
        "memory" when item.Id.Length > 0 => DeleteMemory(c, item.Id),
        "word" or "typo" or "entry" or "context" or "demoted" => LearningRequest(c, HttpMethod.Delete,
            "/v1/learning/item?code=" + Uri.EscapeDataString(item.Code.Replace(" ", "").Replace("'", "")) +
            "&text=" + Uri.EscapeDataString(item.Text), privateFields: [item.Code, item.Text]),
        _ => throw new InvalidOperationException("此记录不支持修改")
    };
}
