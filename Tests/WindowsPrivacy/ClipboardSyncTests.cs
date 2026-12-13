using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using TypeFlow.Core;
using TypeFlow.Native;

internal static class ClipboardSyncTests
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    private sealed class StubHandler(Func<HttpRequestMessage, string?, HttpResponseMessage> responder) : HttpMessageHandler
    {
        public List<(HttpMethod Method, string PathAndQuery, string? Auth, string? Client, string? Body)> Requests { get; } = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string? body = request.Content != null
                ? await request.Content.ReadAsStringAsync(cancellationToken)
                : null;
            string? client = request.Headers.TryGetValues("X-TypeFlow-Client", out var vals)
                ? vals.FirstOrDefault()
                : null;
            Requests.Add((request.Method, request.RequestUri!.PathAndQuery, request.Headers.Authorization?.ToString(), client, body));
            return responder(request, body);
        }
    }

    private static HttpResponseMessage JsonOk(object payload) =>
        new(HttpStatusCode.OK)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
        };

    internal static async Task Run()
    {
        // 1. TextInjector internal clipboard busy guard (nested safe)
        Check(!TextInjector.IsInternalClipboardBusy, "Clipboard busy flag should start false");
        TextInjector.BeginInternalClipboard();
        TextInjector.BeginInternalClipboard();
        Check(TextInjector.IsInternalClipboardBusy, "Nested busy flag should be true");
        TextInjector.EndInternalClipboard();
        Check(TextInjector.IsInternalClipboardBusy, "Busy flag should remain true until outer exits");
        TextInjector.EndInternalClipboard();
        Check(!TextInjector.IsInternalClipboardBusy, "Busy flag should clear after balanced end");

        // 2. End-to-end privacy filtering, upload, polling, recency guard, delete, clear
        var cfg = TypeFlowConfig.CreateDefault();
        cfg.HostUrl = "https://host.invalid";
        cfg.AccessToken = "tok-clip-123";
        cfg.NoLearningTerms = "内部代号";
        cfg.EnableClipboardSync = true;

        long now = 1_750_000_000;
        uint seq = 1;
        string? localClipboard = null;
        var appliedTexts = new List<string>();
        long serverVersion = 1;
        var serverItems = new List<object>();

        using var handler = new StubHandler((req, body) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Post && path == "/v1/clipboard")
            {
                using var doc = JsonDocument.Parse(body!);
                var text = doc.RootElement.GetProperty("text").GetString()!;
                var deviceId = doc.RootElement.GetProperty("device_id").GetString()!;
                var deviceName = doc.RootElement.GetProperty("device_name").GetString()!;
                serverVersion++;
                var item = new
                {
                    id = $"clip-{serverVersion}",
                    text,
                    preview = text,
                    hash = ClipboardSyncManager.ComputeSha256(text),
                    device_id = deviceId,
                    device_name = deviceName,
                    ts = now,
                    expires_at = now + 3600
                };
                serverItems.Insert(0, item);
                return JsonOk(new { ok = true, dropped_sensitive = false, version = serverVersion, item });
            }
            if (req.Method == HttpMethod.Get && path == "/v1/clipboard")
            {
                return JsonOk(new { ok = true, not_modified = false, version = serverVersion, items = serverItems });
            }
            if (req.Method == HttpMethod.Delete && path.StartsWith("/v1/clipboard/", StringComparison.Ordinal))
            {
                var deletedId = path["/v1/clipboard/".Length..];
                serverVersion++;
                serverItems.Clear();
                return JsonOk(new { ok = true, version = serverVersion, deleted_id = deletedId });
            }
            if (req.Method == HttpMethod.Delete && path == "/v1/clipboard")
            {
                serverVersion++;
                int cleared = serverItems.Count;
                serverItems.Clear();
                return JsonOk(new { ok = true, version = serverVersion, cleared });
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var manager = new ClipboardSyncManager(
            http,
            configProvider: () => cfg.Clone(),
            clipboardReader: _ => Task.FromResult(localClipboard),
            clipboardWriter: (text, _, _) =>
            {
                appliedTexts.Add(text);
                localClipboard = text;
                return Task.FromResult(true);
            },
            sequenceReader: () => seq,
            deviceIdProvider: _ => "windows-local-device",
            nowUnixSeconds: () => now);

        // Sensitive, blocked term, and oversized text must NEVER leave the machine
        foreach (var blocked in new[]
        {
            "sk-0123456789abcdefghijkl",
            "13800138000",
            "验证码 345678",
            "这是内部代号文档",
            new string('a', 4001)
        })
        {
            seq++;
            localClipboard = blocked;
            await manager.CheckAndPushLocalClipboardAsync(cfg);
        }
        Check(handler.Requests.Count == 0, "Sensitive, blocked or oversized clipboard text opened a network request");

        // Internal clipboard busy suppresses upload
        seq++;
        localClipboard = "临时替换文本";
        TextInjector.BeginInternalClipboard();
        try
        {
            await manager.CheckAndPushLocalClipboardAsync(cfg);
        }
        finally
        {
            TextInjector.EndInternalClipboard();
        }
        Check(handler.Requests.Count == 0, "Internal TextInjector clipboard activity was uploaded");

        // Normal user copy uploads with expected auth and client headers
        seq++;
        localClipboard = "跨端剪贴板普通文本";
        await manager.CheckAndPushLocalClipboardAsync(cfg);
        Check(handler.Requests.Count == 1, "Normal clipboard copy should upload once");
        var postReq = handler.Requests[0];
        Check(postReq.Method == HttpMethod.Post && postReq.PathAndQuery == "/v1/clipboard" &&
              postReq.Auth == "Bearer tok-clip-123" && postReq.Client == "windows-app",
              "Clipboard POST headers or route mismatch");
        Check(manager.Items.Count == 1 && manager.Items[0].Text == "跨端剪贴板普通文本", "Uploaded item not cached");

        // Same text with a new sequence number is deduplicated by SHA-256
        seq++;
        await manager.CheckAndPushLocalClipboardAsync(cfg);
        Check(handler.Requests.Count == 1, "Duplicate clipboard text hash was re-uploaded");

        // Initial fetch with an OLD remote item (> 120s) should populate Items but NOT overwrite local clipboard
        serverVersion = 10;
        serverItems.Clear();
        serverItems.Add(new
        {
            id = "remote-old",
            text = "旧的远程文本",
            preview = "旧的远程文本",
            hash = ClipboardSyncManager.ComputeSha256("旧的远程文本"),
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 300,
            expires_at = now + 3600
        });
        await manager.SyncNowAsync(force: false);
        Check(manager.Items.Count == 1 && manager.Items[0].Id == "remote-old" && appliedTexts.Count == 0,
            "Stale remote item on initial fetch must not overwrite local clipboard");

        // Subsequent poll with a newer version from another device auto-applies immediately
        serverVersion = 11;
        serverItems.Insert(0, new
        {
            id = "remote-new",
            text = "来自 Mac 的新剪贴板",
            preview = "来自 Mac 的新剪贴板",
            hash = ClipboardSyncManager.ComputeSha256("来自 Mac 的新剪贴板"),
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 5,
            expires_at = now + 3600
        });
        await manager.SyncNowAsync(force: false);
        Check(appliedTexts.Count == 1 && appliedTexts[0] == "来自 Mac 的新剪贴板",
            "Newer remote clipboard item did not auto-apply");

        // Delete item and clear all
        await manager.DeleteItemAsync("remote-new");
        Check(handler.Requests.Any(r => r.Method == HttpMethod.Delete && r.PathAndQuery == "/v1/clipboard/remote-new" && r.Client == "windows-app"),
            "DELETE single clipboard item route or header mismatch");
        Check(manager.Items.All(i => i.Id != "remote-new"), "Deleted item still present");

        await manager.ClearAllAsync();
        Check(handler.Requests.Any(r => r.Method == HttpMethod.Delete && r.PathAndQuery == "/v1/clipboard" && r.Client == "windows-app"),
            "DELETE all clipboard route or header mismatch");
        Check(manager.Items.Count == 0, "ClearAll did not empty local items");

        Console.WriteLine("Clipboard privacy guard, echo dedup, recency rule and CRUD checks passed.");
    }
}
