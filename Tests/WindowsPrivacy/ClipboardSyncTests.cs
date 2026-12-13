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

    private static void RunCryptoTests()
    {
        const string token = "tok-clip-123";

        // Key derivation matches cross-platform SHA-256 contract
        var defaultKey = ClipboardCrypto.DeriveKey(null);
        Check(defaultKey.Length == 32, "Derived key must be 32 bytes");
        Check(Convert.ToHexString(defaultKey).ToLowerInvariant() ==
              "9bf4011a427f37ed5a386034b6430764b47b065309ddfb740d2be1f56fe7af96",
              "Default key derivation mismatch");
        Check(defaultKey.SequenceEqual(ClipboardCrypto.DeriveKey("")), "Empty token must match null default key");
        Check(defaultKey.SequenceEqual(ClipboardCrypto.DeriveKey("   ")), "Whitespace token must match default key");

        var tokenKey = ClipboardCrypto.DeriveKey(token);
        Check(Convert.ToHexString(tokenKey).ToLowerInvariant() ==
              "5dfaaf896315cc30adb65cc487b0099c1e0d9eec9f4f4e745c4f1684b60b3a36",
              "Token key derivation mismatch");
        Check(tokenKey.SequenceEqual(ClipboardCrypto.DeriveKey("  tok-clip-123 \t")),
              "Token trimming must produce identical key");

        // HMAC-SHA256 matches cross-platform reference vector
        var otpHmac = ClipboardCrypto.HmacHex("验证码 345678", token);
        Check(otpHmac == "ead8a3cd13bf6a0c64984df75d58dac2b4142afdeb85b5ae9aeaacafea282ad7",
              "Token HMAC-SHA256 mismatch");
        Check(ClipboardCrypto.HmacHex("验证码 345678", null) ==
              "065c4d273945d38bdcbb5ca6292a83cc0cc648ee03e80b501e2ec21013b29e3b",
              "Default-key HMAC-SHA256 mismatch");
        Check(otpHmac.Length == 64, "HMAC hex must be 64 lowercase hex characters");

        // Round-trip encryption/decryption for OTPs, API keys, Chinese text, and empty string
        foreach (var sample in new[]
        {
            "验证码 345678",
            "sk-0123456789abcdefghijkl",
            "北京市朝阳区望京路8号楼\n密码：P@ssw0rd!2026",
            "跨端剪贴板中文与 Emoji 🔐✨",
            ""
        })
        {
            var ct1 = ClipboardCrypto.Encrypt(sample, token);
            var ct2 = ClipboardCrypto.Encrypt(sample, token);
            Check(ct1 != ct2, "Random 12-byte nonce must make ciphertexts non-deterministic");
            Check(ClipboardCrypto.Decrypt(ct1, token) == sample, $"Decrypt failed for sample: {sample}");
            Check(ClipboardCrypto.Decrypt(ct2, token) == sample, $"Second decrypt failed for sample: {sample}");
            Check(ClipboardCrypto.Decrypt(ct1, "wrong-token") == null, "Wrong token must return null");
            Check(ClipboardCrypto.Decrypt(ct1, null) == null, "Default token must not decrypt token-encrypted ciphertext");

            if (sample.Length > 0)
            {
                Check(!ct1.Contains(sample, StringComparison.Ordinal), "Ciphertext must never contain plaintext");
                var plainB64 = Convert.ToBase64String(Encoding.UTF8.GetBytes(sample));
                Check(!ct1.Contains(plainB64, StringComparison.Ordinal), "Ciphertext must never contain base64 plaintext");
            }
        }

        // Tampered, truncated, and invalid base64 inputs must return null
        var validCt = ClipboardCrypto.Encrypt("sk-secret-value-999", token);
        var raw = Convert.FromBase64String(validCt);
        Check(raw.Length == 12 + Encoding.UTF8.GetByteCount("sk-secret-value-999") + 16,
              "Combined wire format must be 12-byte nonce + ciphertext + 16-byte tag");
        raw[^1] ^= 0x01; // flip last tag byte
        Check(ClipboardCrypto.Decrypt(Convert.ToBase64String(raw), token) == null,
              "Tampered auth tag must fail decryption");
        Check(ClipboardCrypto.Decrypt("not-valid-base64!!!", token) == null,
              "Invalid base64 must return null");
        Check(ClipboardCrypto.Decrypt(Convert.ToBase64String(new byte[27]), token) == null,
              "Payload shorter than 28 bytes must return null");
        Check(ClipboardCrypto.Decrypt("", token) == null, "Empty ciphertext must return null");
    }

    internal static async Task Run()
    {
        // 0. ClipboardCrypto AES-256-GCM contract tests
        RunCryptoTests();

        // 1. TextInjector internal clipboard busy guard (nested safe)
        Check(!TextInjector.IsInternalClipboardBusy, "Clipboard busy flag should start false");
        TextInjector.BeginInternalClipboard();
        TextInjector.BeginInternalClipboard();
        Check(TextInjector.IsInternalClipboardBusy, "Nested busy flag should be true");
        TextInjector.EndInternalClipboard();
        Check(TextInjector.IsInternalClipboardBusy, "Busy flag should remain true until outer exits");
        TextInjector.EndInternalClipboard();
        Check(!TextInjector.IsInternalClipboardBusy, "Busy flag should clear after balanced end");

        // 2. End-to-end E2EE upload, polling, recency guard, anti-echo, delete, clear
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
                var root = doc.RootElement;
                Check(!root.TryGetProperty("text", out _), "POST /v1/clipboard must never include plaintext 'text'");
                int encV = root.GetProperty("enc_v").GetInt32();
                Check(encV == 1, "POST /v1/clipboard must send enc_v = 1");
                var ciphertext = root.GetProperty("ciphertext").GetString()!;
                var hash = root.GetProperty("hash").GetString()!;
                var deviceId = root.GetProperty("device_id").GetString()!;
                var deviceName = root.GetProperty("device_name").GetString()!;
                serverVersion++;
                var item = new
                {
                    id = $"clip-{serverVersion}",
                    enc_v = encV,
                    ciphertext,
                    hash,
                    device_id = deviceId,
                    device_name = deviceName,
                    ts = now,
                    expires_at = now + 3600
                };
                serverItems.Insert(0, item);
                return JsonOk(new { ok = true, version = serverVersion, item });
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
                seq++;
                return Task.FromResult(true);
            },
            sequenceReader: () => seq,
            deviceIdProvider: _ => "windows-local-device",
            nowUnixSeconds: () => now);

        // Oversized and empty clipboard text must never leave the machine
        foreach (var skipped in new[] { "", new string('a', 4001) })
        {
            seq++;
            localClipboard = skipped;
            await manager.CheckAndPushLocalClipboardAsync(cfg);
        }
        Check(handler.Requests.Count == 0, "Empty or oversized clipboard text opened a network request");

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

        // OTPs, API keys, and NoLearningTerms text now sync end-to-end encrypted with zero plaintext on the wire
        var e2eeSamples = new[]
        {
            ("验证码 345678", "345678"),
            ("sk-0123456789abcdefghijkl", "sk-0123456789"),
            ("这是内部代号文档", "内部代号")
        };
        int expectedRequests = 0;
        foreach (var (sampleText, secretSnippet) in e2eeSamples)
        {
            seq++;
            localClipboard = sampleText;
            await manager.CheckAndPushLocalClipboardAsync(cfg);
            expectedRequests++;
            Check(handler.Requests.Count == expectedRequests, $"E2EE sample should upload once: {sampleText}");

            var postReq = handler.Requests[^1];
            Check(postReq.Method == HttpMethod.Post && postReq.PathAndQuery == "/v1/clipboard" &&
                  postReq.Auth == "Bearer tok-clip-123" && postReq.Client == "windows-app",
                  "Clipboard POST headers or route mismatch");
            Check(!string.IsNullOrEmpty(postReq.Body) &&
                  !postReq.Body.Contains(secretSnippet, StringComparison.Ordinal) &&
                  !postReq.Body.Contains(sampleText, StringComparison.Ordinal),
                  "HTTP POST body leaked plaintext secret");

            using var reqDoc = JsonDocument.Parse(postReq.Body!);
            var reqRoot = reqDoc.RootElement;
            Check(reqRoot.GetProperty("enc_v").GetInt32() == 1, "Request enc_v must be 1");
            Check(reqRoot.GetProperty("hash").GetString() == ClipboardCrypto.HmacHex(sampleText, cfg.AccessToken),
                  "Request hash must match HMAC-SHA256");
            Check(ClipboardCrypto.Decrypt(reqRoot.GetProperty("ciphertext").GetString(), cfg.AccessToken) == sampleText,
                  "Request ciphertext must decrypt back to original text");
            Check(manager.Items.Count >= 1 && manager.Items[0].Text == sampleText,
                  "Uploaded E2EE item not decrypted and cached locally");
        }

        // Same text with a new sequence number is deduplicated by HMAC hash
        seq++;
        await manager.CheckAndPushLocalClipboardAsync(cfg);
        Check(handler.Requests.Count == expectedRequests, "Duplicate clipboard text HMAC was re-uploaded");

        // Initial fetch with an OLD remote encrypted item (> 120s) + undecryptable + legacy plaintext items
        serverVersion = 10;
        serverItems.Clear();
        const string oldRemoteText = "旧的远程加密文本";
        serverItems.Add(new
        {
            id = "remote-bad-key",
            enc_v = 1,
            ciphertext = ClipboardCrypto.Encrypt("不可解密内容", "other-token"),
            hash = ClipboardCrypto.HmacHex("不可解密内容", "other-token"),
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 10,
            expires_at = now + 3600
        });
        serverItems.Add(new
        {
            id = "remote-legacy-plain",
            text = "未加密旧记录",
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 5,
            expires_at = now + 3600
        });
        serverItems.Add(new
        {
            id = "remote-old",
            enc_v = 1,
            ciphertext = ClipboardCrypto.Encrypt(oldRemoteText, cfg.AccessToken),
            hash = ClipboardCrypto.HmacHex(oldRemoteText, cfg.AccessToken),
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 300,
            expires_at = now + 3600
        });
        await manager.SyncNowAsync(force: false);
        Check(manager.Items.Count == 1 && manager.Items[0].Id == "remote-old" &&
              manager.Items[0].Text == oldRemoteText && manager.Items[0].Preview == oldRemoteText &&
              appliedTexts.Count == 0,
              "Initial fetch should skip undecryptable/legacy items, decrypt valid item, and not overwrite local clipboard for stale item");

        // Subsequent poll with a newer encrypted secret from another device auto-applies immediately
        const string newRemoteSecret = "sk-remote-secret-9876543210";
        serverVersion = 11;
        serverItems.Insert(0, new
        {
            id = "remote-new",
            enc_v = 1,
            ciphertext = ClipboardCrypto.Encrypt(newRemoteSecret, cfg.AccessToken),
            hash = ClipboardCrypto.HmacHex(newRemoteSecret, cfg.AccessToken),
            device_id = "macos-peer",
            device_name = "MacBook",
            ts = now - 5,
            expires_at = now + 3600
        });
        await manager.SyncNowAsync(force: false);
        Check(appliedTexts.Count == 1 && appliedTexts[0] == newRemoteSecret,
              "Newer remote encrypted clipboard item did not auto-apply");

        // Anti-echo guard: local clipboard change from remote auto-apply must NOT re-upload back to server
        int requestsBeforeEchoCheck = handler.Requests.Count;
        await manager.CheckAndPushLocalClipboardAsync(cfg);
        Check(handler.Requests.Count == requestsBeforeEchoCheck,
              "Auto-applied remote clipboard item echoed back to server");

        // Delete item and clear all
        await manager.DeleteItemAsync("remote-new");
        Check(handler.Requests.Any(r => r.Method == HttpMethod.Delete && r.PathAndQuery == "/v1/clipboard/remote-new" && r.Client == "windows-app"),
            "DELETE single clipboard item route or header mismatch");
        Check(manager.Items.All(i => i.Id != "remote-new"), "Deleted item still present");

        await manager.ClearAllAsync();
        Check(handler.Requests.Any(r => r.Method == HttpMethod.Delete && r.PathAndQuery == "/v1/clipboard" && r.Client == "windows-app"),
            "DELETE all clipboard route or header mismatch");
        Check(manager.Items.Count == 0, "ClearAll did not empty local items");

        Console.WriteLine("Clipboard E2EE crypto, wire format, echo dedup, recency rule and CRUD checks passed.");
    }
}
