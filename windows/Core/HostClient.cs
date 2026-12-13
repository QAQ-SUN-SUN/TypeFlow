using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using TypeFlow.Native;

namespace TypeFlow.Core;

public sealed record HostStreamResult(
    List<string> Candidates,
    int TtftMs,
    int TotalMs,
    string ProfileId,
    string RequestId = ""
)
{
    public int? ServerTtftMs { get; init; }
    public int? FirstCandidateMs { get; init; }
}

public sealed record HostProfilesResponse(
    [property: JsonPropertyName("active_profile_id")] string ActiveProfileId,
    [property: JsonPropertyName("profiles")] List<RemoteProfileInfo> Profiles
);

public sealed class HostClientException(string message) : Exception(message);

/// <summary>
/// Talks exclusively to the user's TypeFlow Host Server.
/// Clients never call external LLM providers directly and never store provider API keys.
/// </summary>
public sealed partial class HostClient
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
            AllowAutoRedirect = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            ConnectTimeout = TimeSpan.FromSeconds(8)
        };
        _http = new HttpClient(handler)
        {
            Timeout = TimeSpan.FromSeconds(30)
        };
    }

    internal static Uri? ParseBaseUrl(string? raw)
    {
        var value = raw?.Trim();
        if (string.IsNullOrEmpty(value) || value.Contains('\\')) return null;
        if (!value.Contains("://"))
        {
            if (value.Contains(":/") || value.StartsWith('/')) return null;
            value = "https://" + value;
        }
        if (!Uri.TryCreate(value, UriKind.Absolute, out var uri) ||
            uri.Scheme is not ("https" or "http") || uri.Host.Length == 0 ||
            uri.UserInfo.Length != 0 || uri.Query.Length != 0 || uri.Fragment.Length != 0)
            return null;
        return uri;
    }

    private static string NormalizeBaseUrl(string raw) =>
        ParseBaseUrl(raw)?.AbsoluteUri.TrimEnd('/') ??
        throw new HostClientException("请填写有效的 TypeFlow 主机地址（如 https://ime.example.com）");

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

    public Task<HostStreamResult> StreamTransformAsync(
        string input,
        TransformAction action,
        TypeFlowConfig config,
        Action<List<string>>? onPartial,
        CancellationToken ct,
        string clientTag = "win-hook") =>
        StreamTransformCoreAsync(_http, input, action, config, onPartial, ct, clientTag);

    internal Task<HostStreamResult> StreamTimedTransformAsync(
        string input,
        TransformAction action,
        TypeFlowConfig config,
        Action<List<string>>? onPartial,
        CancellationToken ct,
        string clientTag,
        string? appCategory,
        ClientTransformTiming? timing) =>
        StreamTransformCoreAsync(_http, input, action, config, onPartial, ct, clientTag, appCategory, timing);

    private async Task<HostStreamResult> StreamTransformCoreAsync(
        HttpClient http,
        string input,
        TransformAction action,
        TypeFlowConfig config,
        Action<List<string>>? onPartial,
        CancellationToken ct,
        string clientTag,
        string? appCategory = null,
        ClientTransformTiming? timing = null)
    {
        if (LocalPrivacyGate.IsSensitive(input) || config.ProtectedTerms.Any(LocalPrivacyGate.IsSensitive) ||
            await Task.Run(() => LocalPrivacyGate.BlocksForeground(), ct).ConfigureAwait(false))
            throw new HostClientException("内容受本地隐私保护");
        var baseUrl = NormalizeBaseUrl(config.HostUrl);
        var sw = Stopwatch.StartNew();
        int? ttftMs = null;
        int? firstCandidateMs = null;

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
                ["preserve_colloquial"] = config.PreserveColloquial,
                ["protected_terms"] = config.ProtectedTerms
            }
        };
        if (appCategory != null)
        {
            payload["app_category"] = appCategory;
        }

        req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");

        long requestSentTimestamp = Stopwatch.GetTimestamp();
        timing?.RecordRequestSent(requestSentTimestamp);
        using var resp = await http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            throw new HostClientException($"主机请求失败 (HTTP {(int)resp.StatusCode})：{TrimPreview(errBody)}");
        }

        await using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);

        List<string> finalCandidates = [];
        int? serverTtft = null;
        int serverTotal = 0;
        string usedProfileId = config.SelectedProfileId;
        string requestId = "";

        while (true)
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
                    RecordFirstCandidate();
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
                    RecordFirstCandidate();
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
            ttftMs ?? (serverTtft is > 0 ? serverTtft.Value : localTotal),
            serverTotal > 0 ? serverTotal : localTotal,
            usedProfileId,
            requestId)
        {
            ServerTtftMs = serverTtft,
            FirstCandidateMs = firstCandidateMs
        };

        void RecordFirstCandidate()
        {
            if (firstCandidateMs.HasValue) return;
            long timestamp = Stopwatch.GetTimestamp();
            firstCandidateMs = (int)Stopwatch.GetElapsedTime(requestSentTimestamp, timestamp).TotalMilliseconds;
            timing?.RecordFirstCandidate(timestamp);
        }
    }

    public async Task SendFeedbackAsync(
        TypeFlowConfig config,
        string requestId,
        string outcome,
        int selectedIndex,
        string original,
        string rejected,
        string accepted,
        CancellationToken ct = default, ClientLatencySample? timing = null, nint sourceWindow = default)
    {
        if (!config.EnableAiFeedback || string.IsNullOrWhiteSpace(outcome)) return;
        if (sourceWindow == 0) sourceWindow = Win32Api.GetForegroundWindow();
        var process = WindowsAppCategory.ProcessName(sourceWindow);
        if (!LearningPolicy.AllowsApp(config, process) || !LearningPolicy.AllowsText(config, original, rejected, accepted) ||
            await Task.Run(() => LocalPrivacyGate.BlocksForeground(sourceWindow), ct).ConfigureAwait(false)) return;
        var current = ConfigStore.Shared.Config;
        if (!current.EnableAiFeedback || config.LearningRevision != current.LearningRevision || !LearningPolicy.SameHost(config, current) ||
            !LearningPolicy.AllowsApp(current, process) || !LearningPolicy.AllowsText(current, original, rejected, accepted)) return;

        if (config.EnableLearningUpload &&
            LearningPolicy.AiCorrection(outcome, selectedIndex, original, rejected, accepted) is { } correction)
            LearningSyncManager.Shared.Record(correction, config, process!);
        await SendFeedbackPayloadAsync(config, new
        {
            request_id = requestId ?? "",
            outcome,
            selected_index = selectedIndex,
            original = original ?? "",
            rejected = rejected ?? "",
            timing,
            accepted = accepted ?? ""
        }, ct);
    }

    internal Task SendTimingAsync(TypeFlowConfig config, string requestId, ClientLatencySample timing)
    {
        var current = ConfigStore.Shared.Config;
        if (!config.EnableAiFeedback || !current.EnableAiFeedback || !LearningPolicy.SameHost(config, current) ||
            config.LearningRevision != current.LearningRevision ||
            string.IsNullOrWhiteSpace(requestId)) return Task.CompletedTask;

        return SendFeedbackPayloadAsync(config, new { request_id = requestId, timing }, CancellationToken.None);
    }

    private async Task SendFeedbackPayloadAsync<T>(TypeFlowConfig config, T payload, CancellationToken ct)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(config.HostUrl)) return;

            var baseUrl = NormalizeBaseUrl(config.HostUrl);
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{baseUrl}/v1/feedback");
            ApplyAuth(req, config.AccessToken);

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
