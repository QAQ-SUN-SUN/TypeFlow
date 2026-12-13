using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using TypeFlow.Native;

namespace TypeFlow.Core;

internal sealed record SyncedClipboardItem(
    string Id,
    string Text,
    string Preview,
    string Hash,
    string DeviceId,
    string DeviceName,
    long Ts,
    long ExpiresAt)
{
    public string DisplayPreview
    {
        get
        {
            var raw = !string.IsNullOrWhiteSpace(Preview) ? Preview : Text;
            var single = raw.Replace("\r", " ").Replace("\n", " ").Trim();
            return single.Length > 100 ? single[..100] + "…" : single;
        }
    }

    public string DisplaySource => string.IsNullOrWhiteSpace(DeviceName) ? DeviceId : DeviceName;

    public string DisplayTime => Ts is > 0 and <= 253402300799
        ? DateTimeOffset.FromUnixTimeSeconds(Ts).ToLocalTime().ToString("MM-dd HH:mm:ss")
        : "—";

    public string DisplayMeta => $"{DisplaySource} · {DisplayTime}";
}

internal static class ClipboardCrypto
{
    private const int NonceSize = 12;
    private const int TagSize = 16;

    internal static byte[] DeriveKey(string? token)
    {
        var secret = (token ?? "").Trim();
        var seed = "typeflow-clipboard-e2ee-v1\n" + (secret.Length == 0 ? "local-default" : secret);
        return SHA256.HashData(Encoding.UTF8.GetBytes(seed));
    }

    internal static string HmacHex(string text, string? token)
    {
        var key = DeriveKey(token);
        var plain = Encoding.UTF8.GetBytes(text);
        return Convert.ToHexString(HMACSHA256.HashData(key, plain)).ToLowerInvariant();
    }

    internal static string Encrypt(string text, string? token)
    {
        var key = DeriveKey(token);
        var plain = Encoding.UTF8.GetBytes(text);
        var nonce = RandomNumberGenerator.GetBytes(NonceSize);
        var ct = new byte[plain.Length];
        var tag = new byte[TagSize];
        using (var aes = new AesGcm(key, TagSize))
        {
            aes.Encrypt(nonce, plain, ct, tag);
        }

        var combined = new byte[NonceSize + ct.Length + TagSize];
        Buffer.BlockCopy(nonce, 0, combined, 0, NonceSize);
        Buffer.BlockCopy(ct, 0, combined, NonceSize, ct.Length);
        Buffer.BlockCopy(tag, 0, combined, NonceSize + ct.Length, TagSize);
        return Convert.ToBase64String(combined);
    }

    internal static string? Decrypt(string? ciphertext, string? token)
    {
        if (string.IsNullOrWhiteSpace(ciphertext)) return null;
        try
        {
            var raw = Convert.FromBase64String(ciphertext);
            if (raw.Length < NonceSize + TagSize) return null;
            var key = DeriveKey(token);
            ReadOnlySpan<byte> nonce = raw.AsSpan(0, NonceSize);
            ReadOnlySpan<byte> ct = raw.AsSpan(NonceSize, raw.Length - NonceSize - TagSize);
            ReadOnlySpan<byte> tag = raw.AsSpan(raw.Length - TagSize, TagSize);
            var plain = new byte[ct.Length];
            using var aes = new AesGcm(key, TagSize);
            aes.Decrypt(nonce, ct, tag, plain);
            return Encoding.UTF8.GetString(plain);
        }
        catch (CryptographicException)
        {
            return null;
        }
        catch (FormatException)
        {
            return null;
        }
    }
}

internal sealed class ClipboardSyncManager
{
    private const int EncryptionVersion = 1;
    private const int MaxClipboardLength = 4000;
    private const int InitialAutoApplyWindowSeconds = 120;
    private const int MaxItems = 20;
    private const string ClientHeaderName = "X-TypeFlow-Client";
    private const string ClientHeaderValue = "windows-app";

    internal static ClipboardSyncManager Shared { get; } = new();

    private readonly HttpClient _http;
    private readonly Func<TypeFlowConfig> _configProvider;
    private readonly Func<CancellationToken, Task<string?>> _clipboardReader;
    private readonly Func<string, string, CancellationToken, Task<bool>> _clipboardWriter;
    private readonly Func<uint> _sequenceReader;
    private readonly Func<TypeFlowConfig, string> _deviceIdProvider;
    private readonly Func<long> _nowUnixSeconds;

    private readonly SemaphoreSlim _opLock = new(1, 1);
    private readonly object _gate = new();

    private CancellationTokenSource? _stop;
    private bool _started;
    private string _destination = "";
    private long _serverVersion;
    private bool _hasInitialFetch;
    private uint _lastObservedSeq;
    private uint _lastAppliedSeq;
    private string _lastSyncedHash = "";
    private List<SyncedClipboardItem> _items = [];
    private string _lastStatus = "等待同步";

    internal event Action? ItemsChanged;

    internal IReadOnlyList<SyncedClipboardItem> Items
    {
        get
        {
            lock (_gate) return _items.ToArray();
        }
    }

    internal string LastStatus
    {
        get
        {
            lock (_gate) return _lastStatus;
        }
    }

    private ClipboardSyncManager()
        : this(CreateDefaultHttpClient(), null, null, null, null, null, null)
    {
    }

    internal ClipboardSyncManager(
        HttpClient http,
        Func<TypeFlowConfig>? configProvider = null,
        Func<CancellationToken, Task<string?>>? clipboardReader = null,
        Func<string, string, CancellationToken, Task<bool>>? clipboardWriter = null,
        Func<uint>? sequenceReader = null,
        Func<TypeFlowConfig, string>? deviceIdProvider = null,
        Func<long>? nowUnixSeconds = null)
    {
        _http = http;
        _configProvider = configProvider ?? (() => ConfigStore.Shared.Config.Clone());
        _clipboardReader = clipboardReader ?? ReadClipboardTextOnUiAsync;
        _clipboardWriter = clipboardWriter ?? WriteClipboardTextOnUiAsync;
        _sequenceReader = sequenceReader ?? SafeGetClipboardSequenceNumber;
        _deviceIdProvider = deviceIdProvider ?? (cfg => LearningSyncManager.DeviceId(cfg));
        _nowUnixSeconds = nowUnixSeconds ?? (() => DateTimeOffset.UtcNow.ToUnixTimeSeconds());
    }

    private static HttpClient CreateDefaultHttpClient()
    {
        var handler = new SocketsHttpHandler
        {
            UseProxy = false,
            AllowAutoRedirect = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            ConnectTimeout = TimeSpan.FromSeconds(8)
        };
        return new HttpClient(handler)
        {
            Timeout = TimeSpan.FromSeconds(15)
        };
    }

    internal void Start()
    {
        CancellationToken token;
        lock (_gate)
        {
            if (_started) return;
            _started = true;
            _stop?.Dispose();
            _stop = new CancellationTokenSource();
            token = _stop.Token;
            _lastObservedSeq = _sequenceReader();
        }
        ConfigStore.Shared.ConfigChanged += OnConfigChanged;
        _ = RunLoopAsync(token);
    }

    internal void Stop()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            if (!_started) return;
            _started = false;
            cts = _stop;
            _stop = null;
        }
        ConfigStore.Shared.ConfigChanged -= OnConfigChanged;
        try { cts?.Cancel(); } catch { }
        cts?.Dispose();
    }

    private void OnConfigChanged()
    {
        var cfg = _configProvider();
        bool changed = EnsureDestination(cfg);
        if (!cfg.EnableClipboardSync)
        {
            SetStatus("已关闭跨端剪贴板同步");
            changed = true;
        }
        if (changed) RaiseItemsChanged();
    }

    private bool EnsureDestination(TypeFlowConfig cfg)
    {
        var dest = LearningSyncManager.Destination(cfg);
        lock (_gate)
        {
            if (_destination == dest) return false;
            _destination = dest;
            _serverVersion = 0;
            _hasInitialFetch = false;
            _lastSyncedHash = "";
            _items = [];
            _lastStatus = cfg.EnableClipboardSync ? "主机配置已更新，等待同步" : "已关闭跨端剪贴板同步";
            return true;
        }
    }

    private async Task RunLoopAsync(CancellationToken ct)
    {
        try
        {
            await Task.Delay(1500, ct).ConfigureAwait(false);
            int tick = 0;
            while (!ct.IsCancellationRequested)
            {
                var cfg = _configProvider();
                if (EnsureDestination(cfg)) RaiseItemsChanged();

                if (cfg.EnableClipboardSync && !string.IsNullOrWhiteSpace(cfg.HostUrl))
                {
                    try
                    {
                        await CheckAndPushLocalClipboardAsync(cfg, ct).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
                    catch
                    {
                        // Background loop should never crash the app.
                    }

                    if (tick % 2 == 0)
                    {
                        try
                        {
                            await PollRemoteAsync(cfg, force: false, ct).ConfigureAwait(false);
                        }
                        catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
                        catch
                        {
                            // Retry on next poll cycle.
                        }
                    }
                    tick++;
                }
                else
                {
                    tick = 0;
                }

                await Task.Delay(1500, ct).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { }
    }

    internal async Task CheckAndPushLocalClipboardAsync(TypeFlowConfig cfg, CancellationToken ct = default)
    {
        if (!cfg.EnableClipboardSync || TextInjector.IsInternalClipboardBusy) return;

        uint seq = _sequenceReader();
        uint internalOnlySeq = TextInjector.LastInternalOnlySequence;
        lock (_gate)
        {
            if (seq == _lastObservedSeq) return;
            if (seq == _lastAppliedSeq || (internalOnlySeq != 0 && seq == internalOnlySeq))
            {
                _lastObservedSeq = seq;
                return;
            }
            _lastObservedSeq = seq;
        }

        var text = await _clipboardReader(ct).ConfigureAwait(false);
        if (TextInjector.IsInternalClipboardBusy) return;
        await UploadTextAsync(cfg, text, explicitPush: false, ct).ConfigureAwait(false);
    }

    internal Task SyncNowAsync(bool force = false) => SyncNowAsync(force, CancellationToken.None);

    internal async Task SyncNowAsync(bool force, CancellationToken ct)
    {
        var cfg = _configProvider();
        if (EnsureDestination(cfg)) RaiseItemsChanged();
        await PollRemoteAsync(cfg, force, ct).ConfigureAwait(false);
    }

    internal Task PushCurrentClipboardAsync() => PushCurrentClipboardAsync(CancellationToken.None);

    internal async Task PushCurrentClipboardAsync(CancellationToken ct)
    {
        var cfg = _configProvider();
        if (EnsureDestination(cfg)) RaiseItemsChanged();
        if (TextInjector.IsInternalClipboardBusy)
        {
            SetStatus("剪贴板正忙，请稍后重试");
            RaiseItemsChanged();
            return;
        }
        var text = await _clipboardReader(ct).ConfigureAwait(false);
        await UploadTextAsync(cfg, text, explicitPush: true, ct).ConfigureAwait(false);
    }

    internal void CopyToLocalClipboard(string text)
    {
        if (string.IsNullOrEmpty(text)) return;
        var hash = ClipboardCrypto.HmacHex(text, _configProvider().AccessToken);
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished)
        {
            lock (_gate)
            {
                _lastSyncedHash = hash;
                _lastStatus = "已复制到本机剪贴板";
            }
            RaiseItemsChanged();
            return;
        }

        void Apply()
        {
            if (ApplyLocalClipboardOnSta(text, hash))
            {
                SetStatus("已复制到本机剪贴板，可直接 Ctrl+V 粘贴");
            }
            else
            {
                SetStatus("写入本机剪贴板失败，请重试");
            }
            RaiseItemsChanged();
        }

        if (dispatcher.CheckAccess()) Apply();
        else _ = dispatcher.InvokeAsync(Apply);
    }

    internal Task DeleteItemAsync(string id) => DeleteItemAsync(id, CancellationToken.None);

    internal async Task DeleteItemAsync(string id, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(id)) return;
        var cfg = _configProvider();
        if (EnsureDestination(cfg)) RaiseItemsChanged();
        var baseUrl = ParseBaseUrl(cfg.HostUrl);
        if (baseUrl == null)
        {
            SetStatus("请先配置有效的主机地址");
            RaiseItemsChanged();
            return;
        }

        await _opLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var dest = LearningSyncManager.Destination(cfg);
            using var req = CreateRequest(HttpMethod.Delete, $"{baseUrl}/v1/clipboard/{Uri.EscapeDataString(id)}", cfg.AccessToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                SetStatus($"删除剪贴板记录失败 (HTTP {(int)resp.StatusCode})");
                RaiseItemsChanged();
                return;
            }

            long version = 0;
            try
            {
                using var doc = JsonDocument.Parse(body);
                version = ReadInt64(doc.RootElement, "version");
            }
            catch (JsonException) { }

            lock (_gate)
            {
                if (_destination != dest) return;
                _items.RemoveAll(item => string.Equals(item.Id, id, StringComparison.Ordinal));
                if (version > _serverVersion) _serverVersion = version;
                _lastStatus = $"已删除选中的云端剪贴板记录 ({DateTime.Now:HH:mm:ss})";
            }
            RaiseItemsChanged();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            SetStatus($"删除失败：{ex.Message}");
            RaiseItemsChanged();
        }
        finally
        {
            _opLock.Release();
        }
    }

    internal Task ClearAllAsync() => ClearAllAsync(CancellationToken.None);

    internal async Task ClearAllAsync(CancellationToken ct)
    {
        var cfg = _configProvider();
        if (EnsureDestination(cfg)) RaiseItemsChanged();
        var baseUrl = ParseBaseUrl(cfg.HostUrl);
        if (baseUrl == null)
        {
            SetStatus("请先配置有效的主机地址");
            RaiseItemsChanged();
            return;
        }

        await _opLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var dest = LearningSyncManager.Destination(cfg);
            using var req = CreateRequest(HttpMethod.Delete, $"{baseUrl}/v1/clipboard", cfg.AccessToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                SetStatus($"清空云端剪贴板失败 (HTTP {(int)resp.StatusCode})");
                RaiseItemsChanged();
                return;
            }

            long version = 0;
            int cleared = 0;
            try
            {
                using var doc = JsonDocument.Parse(body);
                version = ReadInt64(doc.RootElement, "version");
                cleared = (int)ReadInt64(doc.RootElement, "cleared");
            }
            catch (JsonException) { }

            lock (_gate)
            {
                if (_destination != dest) return;
                _items = [];
                if (version > _serverVersion) _serverVersion = version;
                _lastStatus = $"已清空云端剪贴板（共 {cleared} 条）";
            }
            RaiseItemsChanged();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            SetStatus($"清空失败：{ex.Message}");
            RaiseItemsChanged();
        }
        finally
        {
            _opLock.Release();
        }
    }

    internal async Task UploadTextAsync(TypeFlowConfig cfg, string? text, bool explicitPush, CancellationToken ct = default)
    {
        if (EnsureDestination(cfg)) RaiseItemsChanged();

        if (string.IsNullOrEmpty(text))
        {
            if (explicitPush)
            {
                SetStatus("本机剪贴板当前没有可推送的文本");
                RaiseItemsChanged();
            }
            return;
        }

        if (text.Length > MaxClipboardLength)
        {
            if (explicitPush)
            {
                SetStatus($"剪贴板文本超过 {MaxClipboardLength} 字符上限，未同步");
                RaiseItemsChanged();
            }
            return;
        }

        var hash = ClipboardCrypto.HmacHex(text, cfg.AccessToken);
        if (!explicitPush)
        {
            lock (_gate)
            {
                if (string.Equals(hash, _lastSyncedHash, StringComparison.OrdinalIgnoreCase)) return;
            }
        }

        var baseUrl = ParseBaseUrl(cfg.HostUrl);
        if (baseUrl == null)
        {
            if (explicitPush)
            {
                SetStatus("请先配置有效的主机地址");
                RaiseItemsChanged();
            }
            return;
        }

        await _opLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var dest = LearningSyncManager.Destination(cfg);
            var ciphertext = ClipboardCrypto.Encrypt(text, cfg.AccessToken);
            var payload = new
            {
                enc_v = EncryptionVersion,
                ciphertext,
                hash,
                device_id = _deviceIdProvider(cfg),
                device_name = GetDeviceName()
            };
            using var req = CreateRequest(HttpMethod.Post, $"{baseUrl}/v1/clipboard", cfg.AccessToken);
            req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                SetStatus($"推送剪贴板失败 (HTTP {(int)resp.StatusCode})");
                if (explicitPush) RaiseItemsChanged();
                return;
            }

            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            long version = ReadInt64(root, "version");
            SyncedClipboardItem? uploaded = root.TryGetProperty("item", out var itemProp) &&
                itemProp.ValueKind == JsonValueKind.Object
                ? ParseItem(itemProp, cfg.AccessToken)
                : null;

            lock (_gate)
            {
                if (_destination != dest) return;
                _lastSyncedHash = !string.IsNullOrEmpty(uploaded?.Hash) ? uploaded.Hash : hash;
                if (version > _serverVersion) _serverVersion = version;
                if (uploaded != null)
                {
                    _items.RemoveAll(existing =>
                        string.Equals(existing.Id, uploaded.Id, StringComparison.Ordinal) ||
                        (!string.IsNullOrEmpty(uploaded.Hash) &&
                         string.Equals(existing.Hash, uploaded.Hash, StringComparison.OrdinalIgnoreCase)));
                    _items.Insert(0, uploaded);
                    if (_items.Count > MaxItems) _items.RemoveRange(MaxItems, _items.Count - MaxItems);
                }
                _lastStatus = $"已加密推送本机剪贴板 ({DateTime.Now:HH:mm:ss})";
            }
            RaiseItemsChanged();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            SetStatus($"推送剪贴板失败：{ex.Message}");
            if (explicitPush) RaiseItemsChanged();
        }
        finally
        {
            _opLock.Release();
        }
    }

    private async Task PollRemoteAsync(TypeFlowConfig cfg, bool force, CancellationToken ct)
    {
        var baseUrl = ParseBaseUrl(cfg.HostUrl);
        if (baseUrl == null)
        {
            if (force)
            {
                SetStatus("请先配置有效的主机地址");
                RaiseItemsChanged();
            }
            return;
        }

        await _opLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var dest = LearningSyncManager.Destination(cfg);
            long since;
            bool wasInitialFetch;
            long prevVersion;
            string prevHash;
            lock (_gate)
            {
                if (_destination != dest) return;
                since = force ? 0 : _serverVersion;
                wasInitialFetch = _hasInitialFetch;
                prevVersion = _serverVersion;
                prevHash = _lastSyncedHash;
            }

            using var req = CreateRequest(HttpMethod.Get, $"{baseUrl}/v1/clipboard?since={since}&limit={MaxItems}", cfg.AccessToken);
            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                SetStatus($"拉取剪贴板失败 (HTTP {(int)resp.StatusCode})");
                if (force) RaiseItemsChanged();
                return;
            }

            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            bool notModified = root.TryGetProperty("not_modified", out var nmProp) &&
                nmProp.ValueKind == JsonValueKind.True;
            long version = ReadInt64(root, "version");

            if (notModified && !force)
            {
                lock (_gate)
                {
                    if (_destination != dest) return;
                    _hasInitialFetch = true;
                    if (version > _serverVersion) _serverVersion = version;
                }
                return;
            }

            var parsed = new List<SyncedClipboardItem>();
            if (root.TryGetProperty("items", out var itemsEl) && itemsEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var entry in itemsEl.EnumerateArray())
                {
                    if (entry.ValueKind != JsonValueKind.Object) continue;
                    var item = ParseItem(entry, cfg.AccessToken);
                    if (item != null) parsed.Add(item);
                }
            }

            SyncedClipboardItem? latest = parsed.OrderByDescending(i => i.Ts).FirstOrDefault();
            var localDeviceId = _deviceIdProvider(cfg);
            string latestHash = latest != null
                ? (!string.IsNullOrEmpty(latest.Hash) ? latest.Hash : ClipboardCrypto.HmacHex(latest.Text, cfg.AccessToken))
                : "";

            bool shouldAutoApply = false;
            if (cfg.EnableClipboardSync &&
                latest != null &&
                !string.IsNullOrEmpty(latest.Text) &&
                !string.Equals(latest.DeviceId, localDeviceId, StringComparison.Ordinal) &&
                !string.Equals(latestHash, prevHash, StringComparison.OrdinalIgnoreCase))
            {
                if (!wasInitialFetch)
                {
                    long age = Math.Abs(_nowUnixSeconds() - latest.Ts);
                    shouldAutoApply = latest.Ts > 0 && age <= InitialAutoApplyWindowSeconds;
                }
                else
                {
                    shouldAutoApply = version > prevVersion;
                }
            }

            lock (_gate)
            {
                if (_destination != dest) return;
                _items = parsed;
                _hasInitialFetch = true;
                if (version > _serverVersion) _serverVersion = version;
                _lastStatus = parsed.Count == 0
                    ? $"已同步，云端暂无记录 ({DateTime.Now:HH:mm:ss})"
                    : $"已同步 {parsed.Count} 条记录 ({DateTime.Now:HH:mm:ss})";
            }

            if (shouldAutoApply && latest != null)
            {
                bool applied = await _clipboardWriter(latest.Text, latestHash, ct).ConfigureAwait(false);
                if (applied)
                {
                    lock (_gate)
                    {
                        if (_destination == dest)
                        {
                            _lastSyncedHash = latestHash;
                            _lastStatus = $"已同步来自 {latest.DisplaySource} 的剪贴板，可直接 Ctrl+V ({DateTime.Now:HH:mm:ss})";
                        }
                    }
                }
            }

            RaiseItemsChanged();
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex)
        {
            SetStatus($"同步剪贴板失败：{ex.Message}");
            if (force) RaiseItemsChanged();
        }
        finally
        {
            _opLock.Release();
        }
    }

    private static HttpRequestMessage CreateRequest(HttpMethod method, string url, string accessToken)
    {
        var req = new HttpRequestMessage(method, url);
        if (!string.IsNullOrWhiteSpace(accessToken))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken.Trim());
        }
        req.Headers.TryAddWithoutValidation(ClientHeaderName, ClientHeaderValue);
        return req;
    }

    private static string? ParseBaseUrl(string? hostUrl) =>
        HostClient.ParseBaseUrl(hostUrl)?.AbsoluteUri.TrimEnd('/');

    private static string GetDeviceName() =>
        string.IsNullOrWhiteSpace(Environment.MachineName) ? "Windows" : Environment.MachineName;

    private static string BuildPreview(string text)
    {
        var single = text.Replace("\r", " ").Replace("\n", " ").Trim();
        return single.Length > 100 ? single[..100] + "…" : single;
    }

    private static SyncedClipboardItem? ParseItem(JsonElement el, string? accessToken)
    {
        var id = ReadString(el, "id");
        long encV = ReadInt64(el, "enc_v");
        var ciphertext = ReadString(el, "ciphertext");
        if (encV != EncryptionVersion || string.IsNullOrWhiteSpace(ciphertext))
            return null;

        var text = ClipboardCrypto.Decrypt(ciphertext, accessToken);
        if (string.IsNullOrEmpty(text))
            return null;

        var hash = ReadString(el, "hash");
        if (string.IsNullOrEmpty(hash))
            hash = ClipboardCrypto.HmacHex(text, accessToken);
        var deviceId = ReadString(el, "device_id");
        var deviceName = ReadString(el, "device_name");
        long ts = ReadInt64(el, "ts");
        long expiresAt = ReadInt64(el, "expires_at");
        return new SyncedClipboardItem(id, text, BuildPreview(text), hash, deviceId, deviceName, ts, expiresAt);
    }

    private static string ReadString(JsonElement el, string name) =>
        el.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString() ?? ""
            : "";

    private static long ReadInt64(JsonElement el, string name)
    {
        if (!el.TryGetProperty(name, out var prop) || prop.ValueKind != JsonValueKind.Number) return 0;
        if (prop.TryGetInt64(out var val)) return val;
        if (prop.TryGetDouble(out var dbl) && double.IsFinite(dbl)) return (long)dbl;
        return 0;
    }

    private static uint SafeGetClipboardSequenceNumber()
    {
        try { return Win32Api.GetClipboardSequenceNumber(); }
        catch { return 0; }
    }

    private static async Task<string?> ReadClipboardTextOnUiAsync(CancellationToken ct)
    {
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished)
            return null;
        try
        {
            return await dispatcher.InvokeAsync<string?>(() =>
            {
                try
                {
                    return System.Windows.Clipboard.ContainsText() ? System.Windows.Clipboard.GetText() : null;
                }
                catch
                {
                    return null;
                }
            }, System.Windows.Threading.DispatcherPriority.Normal, ct).Task.ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch
        {
            return null;
        }
    }

    private async Task<bool> WriteClipboardTextOnUiAsync(string text, string hash, CancellationToken ct)
    {
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted || dispatcher.HasShutdownFinished)
            return false;
        try
        {
            return await dispatcher.InvokeAsync(
                () => ApplyLocalClipboardOnSta(text, hash),
                System.Windows.Threading.DispatcherPriority.Normal,
                ct).Task.ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch
        {
            return false;
        }
    }

    private bool ApplyLocalClipboardOnSta(string text, string hash)
    {
        try
        {
            TextInjector.BeginInternalClipboard();
            try
            {
                System.Windows.Clipboard.SetText(text);
                var seq = _sequenceReader();
                lock (_gate)
                {
                    _lastAppliedSeq = seq;
                    _lastObservedSeq = seq;
                    _lastSyncedHash = hash;
                }
                return true;
            }
            finally
            {
                TextInjector.EndInternalClipboard();
            }
        }
        catch
        {
            return false;
        }
    }

    private void SetStatus(string status)
    {
        lock (_gate) _lastStatus = status;
    }

    private void RaiseItemsChanged() => ItemsChanged?.Invoke();
}
