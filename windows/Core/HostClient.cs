using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TypeFlow.Core;

public sealed record HostStreamResult(
    List<string> Candidates,
    int TtftMs,
    int TotalMs,
    string ProfileId,
    string RequestId = ""
);

public sealed record HostProfilesResponse(
    [property: JsonPropertyName("active_profile_id")] string ActiveProfileId,
    [property: JsonPropertyName("profiles")] List<RemoteProfileInfo> Profiles
);

public sealed class HostClientException(string message) : Exception(message);

/// <summary>
/// Talks exclusively to the user's TypeFlow Host Server.
/// Clients never call external LLM providers directly and never store provider API keys.
/// </summary>
public sealed class HostClient
{
    public static HostClient Shared { get; } = new();

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly HttpClient _http;

    private HostClient()
    {
        var handler = new SocketsHttpHandler
        {
            UseProxy = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            ConnectTimeout = TimeSpan.FromSeconds(8)
        };
        _http = new HttpClient(handler)
        {
            Timeout = TimeSpan.FromSeconds(30)
        };
    }

    private static string NormalizeBaseUrl(string raw)
    {
        var trimmed = (raw ?? "").Trim().TrimEnd('/');
        if (string.IsNullOrEmpty(trimmed))
        {
            throw new HostClientException("请先在设置中填写 TypeFlow 主机地址（如 http://192.168.1.10:8765）");
        }
        if (!trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
            !trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = "http://" + trimmed;
        }
        return trimmed;
    }

    private static void ApplyAuth(HttpRequestMessage req, string token)
    {
        if (!string.IsNullOrWhiteSpace(token))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token.Trim());
        }
    }

    public async Task<HostProfilesResponse> FetchProfilesAsync(string hostUrl, string accessToken, CancellationToken ct = default)
    {
        var baseUrl = NormalizeBaseUrl(hostUrl);
        using var req = new HttpRequestMessage(HttpMethod.Get, $"{baseUrl}/v1/profiles");
        ApplyAuth(req, accessToken);

        using var resp = await _http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);

        if (!resp.IsSuccessStatusCode)
        {
            throw new HostClientException($"连接主机失败 (HTTP {(int)resp.StatusCode})：{TrimPreview(body)}");
        }

        var decoded = JsonSerializer.Deserialize<HostProfilesResponse>(body, JsonOptions);
        if (decoded == null)
        {
            throw new HostClientException("主机返回的模型列表格式无效");
        }
        return decoded;
    }

    public async Task<HostStreamResult> StreamTransformAsync(
        string input,
        TransformAction action,
        TypeFlowConfig config,
        Action<List<string>>? onPartial,
        CancellationToken ct,
        string clientTag = "win-hook")
    {
        var baseUrl = NormalizeBaseUrl(config.HostUrl);
        var sw = Stopwatch.StartNew();
        int? ttftMs = null;

        using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl}/v1/transform");
        ApplyAuth(req, config.AccessToken);

        var payload = new Dictionary<string, object?>
        {
            ["text"] = input,
            ["action"] = action.ToApiName(),
            ["profile_id"] = string.IsNullOrWhiteSpace(config.SelectedProfileId) ? null : config.SelectedProfileId,
            ["client"] = string.IsNullOrWhiteSpace(clientTag) ? "win-hook" : clientTag,
            ["options"] = new Dictionary<string, object>
            {
                ["suppress_trailing_period"] = config.SuppressTrailingPeriod,
                ["add_cjk_spacing"] = config.AddCjkSpacing,
                ["enable_multi_candidates"] = config.EnableMultiCandidates,
                ["protected_terms"] = config.ProtectedTerms
            }
        };

        req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");

        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            throw new HostClientException($"主机请求失败 (HTTP {(int)resp.StatusCode})：{TrimPreview(errBody)}");
        }

        await using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);

        List<string> finalCandidates = [];
        int serverTtft = 0;
        int serverTotal = 0;
        string usedProfileId = config.SelectedProfileId;
        string requestId = "";

        while (!reader.EndOfStream)
        {
            ct.ThrowIfCancellationRequested();
            var line = await reader.ReadLineAsync(ct);
            if (line == null) break;

            var trimmed = line.Trim();
            if (!trimmed.StartsWith("data:", StringComparison.Ordinal)) continue;

            var dataJson = trimmed[5..].Trim();
            if (string.IsNullOrEmpty(dataJson)) continue;

            using var doc = JsonDocument.Parse(dataJson);
            var root = doc.RootElement;
            var eventType = root.TryGetProperty("type", out var tProp) ? tProp.GetString() : null;

            if (eventType == "error")
            {
                var msg = root.TryGetProperty("message", out var mProp) ? mProp.GetString() : "主机返回未知错误";
                throw new HostClientException(msg ?? "主机返回未知错误");
            }

            if (eventType == "delta")
            {
                var candidates = ParseCandidateArray(root);
                if (candidates.Count > 0)
                {
                    ttftMs ??= (int)sw.ElapsedMilliseconds;
                    finalCandidates = candidates;
                    onPartial?.Invoke(candidates);
                }
            }
            else if (eventType == "done")
            {
                var candidates = ParseCandidateArray(root);
                if (candidates.Count > 0)
                {
                    finalCandidates = candidates;
                }
                if (root.TryGetProperty("ttft_ms", out var ttftProp) && ttftProp.TryGetInt32(out var tv))
                {
                    serverTtft = tv;
                }
                if (root.TryGetProperty("total_ms", out var totProp) && totProp.TryGetInt32(out var totv))
                {
                    serverTotal = totv;
                }
                if (root.TryGetProperty("profile_id", out var pProp) && pProp.ValueKind == JsonValueKind.String)
                {
                    usedProfileId = pProp.GetString() ?? usedProfileId;
                }
                if (root.TryGetProperty("request_id", out var rProp) && rProp.ValueKind == JsonValueKind.String)
                {
                    requestId = rProp.GetString() ?? "";
                }
                break;
            }
        }

        sw.Stop();
        if (finalCandidates.Count == 0)
        {
            throw new HostClientException("主机未返回有效转换结果");
        }

        var localTotal = (int)sw.ElapsedMilliseconds;
        return new HostStreamResult(
            finalCandidates,
            ttftMs ?? (serverTtft > 0 ? serverTtft : localTotal),
            serverTotal > 0 ? serverTotal : localTotal,
            usedProfileId,
            requestId
        );
    }

    public async Task SendFeedbackAsync(
        TypeFlowConfig config,
        string requestId,
        string outcome,
        int selectedIndex,
        string original,
        string rejected,
        string accepted,
        CancellationToken ct = default)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(config.HostUrl) || string.IsNullOrWhiteSpace(outcome))
            {
                return;
            }

            var baseUrl = NormalizeBaseUrl(config.HostUrl);
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl}/v1/feedback");
            ApplyAuth(req, config.AccessToken);

            var payload = new Dictionary<string, object?>
            {
                ["request_id"] = requestId ?? "",
                ["outcome"] = outcome,
                ["selected_index"] = selectedIndex,
                ["original"] = original ?? "",
                ["rejected"] = rejected ?? "",
                ["accepted"] = accepted ?? ""
            };

            req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(5));
            using var resp = await _http.SendAsync(req, timeoutCts.Token).ConfigureAwait(false);
        }
        catch
        {
            // Best-effort feedback reporting; never surface errors or block typing.
        }
    }

    private static List<string> ParseCandidateArray(JsonElement root)
    {
        var list = new List<string>();
        if (root.TryGetProperty("candidates", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in arr.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                {
                    var s = item.GetString();
                    if (!string.IsNullOrEmpty(s))
                    {
                        list.Add(s);
                    }
                }
            }
        }
        return list;
    }

    private static string TrimPreview(string text)
    {
        var clean = text.Replace("\r", " ").Replace("\n", " ").Trim();
        return clean.Length > 180 ? clean[..180] : clean;
    }
}
