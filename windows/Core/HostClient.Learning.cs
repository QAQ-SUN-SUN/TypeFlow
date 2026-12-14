using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;

namespace TypeFlow.Core;

public sealed partial class HostClient
{
    private static readonly JsonSerializerOptions LearningJson = new(JsonSerializerDefaults.Web);

    // The host reads exactly Content-Length bytes. Streaming JsonContent can use
    // chunked HTTP/1.1, which older hosts interpret as an empty JSON object.
    internal static StringContent LearningContent(object body) =>
        new(JsonSerializer.Serialize(body, LearningJson), Encoding.UTF8, "application/json");

    private async Task<string> LearningRequest(TypeFlowConfig config, HttpMethod method, string endpoint,
        Func<object>? body = null, IEnumerable<string>? privateFields = null, CancellationToken ct = default)
    {
        if (privateFields != null && (privateFields.Any(LocalPrivacyGate.IsSensitive) ||
            await Task.Run(() => LocalPrivacyGate.BlocksForeground(), ct).ConfigureAwait(false)))
            throw new HostClientException("内容受本地隐私保护");
        using var request = new HttpRequestMessage(method, NormalizeBaseUrl(config.HostUrl) + endpoint);
        ApplyAuth(request, config.AccessToken);
        if (body != null) request.Content = LearningContent(body());
        using var response = await _http.SendAsync(request, ct).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotModified) return "";
        response.EnsureSuccessStatusCode();
        return await response.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
    }

    internal Task<string> Lexicon(TypeFlowConfig c, bool rime = false) =>
        LearningRequest(c, HttpMethod.Get, "/v1/lexicon/sync" + (rime ? "?format=rime" : ""));
    internal Task<string> Entries(TypeFlowConfig c) => LearningRequest(c, HttpMethod.Get, "/v1/lexicon/entries");
    internal Task<string> Memory(TypeFlowConfig c) => LearningRequest(c, HttpMethod.Get, "/v1/memory");
    internal Task<string> Bundle(TypeFlowConfig c, long since) => LearningRequest(c, HttpMethod.Get, $"/v1/learning/bundle?since={since}");
    internal Task AddTerm(TypeFlowConfig c, string term, string pinyin, bool pin) => pin
        ? LearningRequest(c, HttpMethod.Post, "/v1/memory", () => new { term, pinyin }, [term, pinyin])
        : LearningRequest(c, HttpMethod.Post, "/v1/lexicon/sync",
            () => new { device_id = LearningSyncManager.DeviceId(c), upserts = new[] { new { term, pinyin, source = "client_sync" } } }, [term, pinyin]);
    internal Task DeleteMemory(TypeFlowConfig c, string id) =>
        LearningRequest(c, HttpMethod.Delete, "/v1/memory/" + Uri.EscapeDataString(id));
    internal async Task DeleteTerm(TypeFlowConfig c, string id, string term, string code)
    {
        try
        {
            await LearningRequest(c, HttpMethod.Delete, "/v1/lexicon/entries/" + Uri.EscapeDataString(id), privateFields: [term, code]);
        }
        catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.NotFound) { }
        await LearningRequest(c, HttpMethod.Delete, "/v1/learning/item?code=" + Uri.EscapeDataString(code) +
            "&text=" + Uri.EscapeDataString(term), privateFields: [term, code]);
    }
    internal Task BlockTermAsync(TypeFlowConfig c, string term) =>
        LearningRequest(c, HttpMethod.Delete, "/v1/learning/item?code=&text=" + Uri.EscapeDataString(term),
            privateFields: [term]);

    internal Task<string> SendControlAsync(TypeFlowConfig c, string op, string code, string text,
        string prevText = "", CancellationToken ct = default) =>
        LearningRequest(c, HttpMethod.Post, "/v1/learning/control",
            () => new
            {
                op = (op ?? "").Trim().ToLowerInvariant(),
                code = code ?? "",
                text = text ?? "",
                prev_text = prevText ?? "",
                device_id = LearningSyncManager.DeviceId(c),
            },
            [code ?? "", text ?? "", prevText ?? ""], ct);

    internal Task<string> SendEvents(TypeFlowConfig c, JsonElement[] events, CancellationToken token) =>
        LearningRequest(c, HttpMethod.Post, "/v1/learning/events", () => new { device_id = LearningSyncManager.DeviceId(c), events },
            events.SelectMany(LearningSyncManager.TextFields), token);
}
