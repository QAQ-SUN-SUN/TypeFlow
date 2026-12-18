using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TypeFlow.Core;

public sealed class UpdateAssetInfo
{
    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("url")]
    public string Url { get; set; } = "";

    [JsonPropertyName("sha256")]
    public string Sha256 { get; set; } = "";

    [JsonPropertyName("tsf_dll_sha256")]
    public string TsfDllSha256 { get; set; } = "";

    [JsonPropertyName("tsf_x86_dll_sha256")]
    public string TsfX86DllSha256 { get; set; } = "";

    [JsonPropertyName("size")]
    public long Size { get; set; }
}

public sealed class UpdateCheckResult
{
    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; } = true;

    [JsonPropertyName("platform")]
    public string Platform { get; set; } = "windows";

    [JsonPropertyName("current_version")]
    public string CurrentVersion { get; set; } = "";

    [JsonPropertyName("latest_version")]
    public string LatestVersion { get; set; } = "";

    [JsonPropertyName("has_update")]
    public bool HasUpdate { get; set; }

    [JsonPropertyName("mandatory")]
    public bool Mandatory { get; set; }

    [JsonPropertyName("release_tag")]
    public string ReleaseTag { get; set; } = "";

    [JsonPropertyName("release_url")]
    public string ReleaseUrl { get; set; } = "";

    [JsonPropertyName("release_notes")]
    public string ReleaseNotes { get; set; } = "";

    [JsonPropertyName("download_url")]
    public string DownloadUrl { get; set; } = "";

    [JsonPropertyName("sha256")]
    public string Sha256 { get; set; } = "";

    [JsonPropertyName("source")]
    public string Source { get; set; } = "";

    [JsonPropertyName("assets")]
    public Dictionary<string, UpdateAssetInfo?> Assets { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    public UpdateAssetInfo? AppExeAsset =>
        Assets.TryGetValue("app_exe", out var a) ? a : null;

    public UpdateAssetInfo? TsfPackageAsset =>
        Assets.TryGetValue("tsf_package", out var a) ? a : null;
}

public sealed class UpdateManager
{
    public static UpdateManager Shared { get; } = new();

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true
    };

    private readonly HttpClient _http;

    private UpdateManager()
    {
        _http = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(30)
        };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd($"TypeFlow-Windows/{CurrentVersion}");
    }

    public static string CurrentVersion
    {
        get
        {
            var asm = Assembly.GetExecutingAssembly();
            var info = asm.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
            if (!string.IsNullOrWhiteSpace(info))
            {
                var plusIdx = info.IndexOf('+');
                return (plusIdx > 0 ? info[..plusIdx] : info).TrimStart('v', 'V');
            }
            var v = asm.GetName().Version;
            return v != null ? $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}" : "1.0.4";
        }
    }

    public async Task<UpdateCheckResult> CheckForUpdatesAsync(
        TypeFlowConfig config,
        bool force = false,
        CancellationToken ct = default,
        bool trustedManifestOnly = false)
    {
        var current = CurrentVersion;

        // 1. 优先请求 TypeFlow 主机统一更新接口（支持代理统一出口与缓存）
        var host = HostClient.ParseBaseUrl(config.HostUrl);
        if (host != null && (!trustedManifestOnly || QuietAppUpdate.TrustedTransport(host)))
        {
            try
            {
                var baseUrl = host.AbsoluteUri.TrimEnd('/');

                var channel = string.IsNullOrWhiteSpace(config.UpdateChannel) ? "stable" : config.UpdateChannel.Trim();
                var url = $"{baseUrl}/v1/updates/check?platform=windows&arch=x64&current_version={Uri.EscapeDataString(current)}&channel={Uri.EscapeDataString(channel)}&force={(force ? "true" : "false")}";

                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                if (!string.IsNullOrWhiteSpace(config.AccessToken))
                {
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", config.AccessToken.Trim());
                }

                using var resp = await _http.SendAsync(req, ct);
                if (resp.IsSuccessStatusCode)
                {
                    var body = await resp.Content.ReadAsStringAsync(ct);
                    var parsed = JsonSerializer.Deserialize<UpdateCheckResult>(body, JsonOptions);
                    if (parsed != null)
                    {
                        parsed.CurrentVersion = current;
                        parsed.Source = "host";
                        return parsed;
                    }
                }
            }
            catch
            {
                // 主机未升级或暂不可达，降级直连 GitHub Releases
            }
        }

        // 2. 降级直连 GitHub Releases API
        var repo = string.IsNullOrWhiteSpace(config.UpdateRepo) ? "QAQ-SUN-SUN/TypeFlow" : config.UpdateRepo.Trim();
        return await CheckGitHubReleaseDirectlyAsync(repo, current, ct);
    }

    private async Task<UpdateCheckResult> CheckGitHubReleaseDirectlyAsync(
        string repo,
        string currentVersion,
        CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/repos/{repo}/releases/latest");
        req.Headers.Accept.ParseAdd("application/vnd.github+json");
        using var resp = await _http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"检查更新失败 (HTTP {(int)resp.StatusCode})");
        }

        using var doc = JsonDocument.Parse(body);
        var root = doc.RootElement;
        var tag = root.TryGetProperty("tag_name", out var tagEl) ? (tagEl.GetString() ?? "") : "";
        var latest = tag.TrimStart('v', 'V');
        var releaseUrl = root.TryGetProperty("html_url", out var urlEl) ? (urlEl.GetString() ?? "") : "";
        var notes = root.TryGetProperty("body", out var bodyEl) ? (bodyEl.GetString() ?? "") : "";

        UpdateAssetInfo? exeAsset = null;
        UpdateAssetInfo? tsfAsset = null;

        if (root.TryGetProperty("assets", out var assetsEl) && assetsEl.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in assetsEl.EnumerateArray())
            {
                var name = item.TryGetProperty("name", out var nEl) ? (nEl.GetString() ?? "") : "";
                var dl = item.TryGetProperty("browser_download_url", out var dEl) ? (dEl.GetString() ?? "") : "";
                var size = item.TryGetProperty("size", out var sEl) && sEl.TryGetInt64(out var sVal) ? sVal : 0L;
                if (string.IsNullOrWhiteSpace(name) || string.IsNullOrWhiteSpace(dl)) continue;

                var lower = name.ToLowerInvariant();
                if (lower == "typeflow.exe" || (lower.EndsWith(".exe") && lower.Contains("typeflow")))
                {
                    var digest = item.TryGetProperty("digest", out var digestEl) ? digestEl.GetString() : null;
                    exeAsset = new UpdateAssetInfo { Name = name, Url = dl, Size = size,
                        Sha256 = digest?.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase) == true ? digest[7..] : "" };
                }
                else if (lower.Contains("tsf") && lower.EndsWith(".zip"))
                {
                    var digest = item.TryGetProperty("digest", out var digestEl) ? digestEl.GetString() : null;
                    tsfAsset = new UpdateAssetInfo { Name = name, Url = dl, Size = size,
                        Sha256 = digest?.StartsWith("sha256:", StringComparison.OrdinalIgnoreCase) == true ? digest[7..] : "" };
                }
            }
        }

        var result = new UpdateCheckResult
        {
            Enabled = true,
            Platform = "windows",
            CurrentVersion = currentVersion,
            LatestVersion = latest,
            HasUpdate = CompareSemVer(latest, currentVersion) > 0,
            ReleaseTag = tag,
            ReleaseUrl = releaseUrl,
            ReleaseNotes = notes,
            DownloadUrl = exeAsset?.Url ?? "",
            Source = "github_direct",
            Assets = new Dictionary<string, UpdateAssetInfo?>(StringComparer.OrdinalIgnoreCase)
            {
                ["app_exe"] = exeAsset,
                ["tsf_package"] = tsfAsset
            }
        };
        return result;
    }

    internal async Task ApplyUpdateAsync(TypeFlowConfig config, UpdateCheckResult update, QuietAppUpdate? prepared, bool confirmedHttp,
        Action<string>? onProgress = null, CancellationToken ct = default, bool includeTsf = true)
    {
        var pending = prepared;
        try
        {
            if (pending == null)
            {
                onProgress?.Invoke("正在下载并校验新版 TypeFlow…");
                pending = await Task.Run(() => QuietAppUpdate.PrepareAsync(config, update, ct, confirmedHttp), ct);
            }
            if (pending == null)
                throw new InvalidOperationException("无法安全更新。请使用普通账号运行 TypeFlow.exe，并检查更新源地址、版本与 SHA-256 校验值。");

            // The helper owns the staged files once it has started. A normal exit
            // without an explicit install request must never relaunch the app.
            if (includeTsf)
            {
                try
                {
                    await UpdateInstalledTsfAsync(config, update.TsfPackageAsset, confirmedHttp, onProgress, ct);
                }
                catch (System.ComponentModel.Win32Exception ex) when (ex.NativeErrorCode == 1223)
                {
                    onProgress?.Invoke("已跳过 TSF 管理员授权，继续静默更新主程序…");
                }
            }
            onProgress?.Invoke("正在替换主程序并重启 TypeFlow…");
            pending.ApplyAfterExit(restart: true);
        }
        catch
        {
            pending?.Discard();
            throw;
        }
    }

    internal async Task UpgradeInstalledTsfOnlyAsync(TypeFlowConfig config, UpdateAssetInfo? asset,
        bool confirmedHttp, Action<string>? onProgress = null, CancellationToken ct = default)
    {
        if (!NeedsTsfUpgrade(asset))
        {
            onProgress?.Invoke("TSF 底层组件已是最新，无需管理员授权。");
            return;
        }
        await UpdateInstalledTsfAsync(config, asset, confirmedHttp, onProgress, ct);
        onProgress?.Invoke("TSF 底层组件更新完成（已打开的应用需重开以加载新 DLL）。");
    }

    private const string TsfDll = "TypeFlowTSF.dll";

    private static string DefaultTsfRoot =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "TypeFlow");

    internal static bool HasInstalledTsf(string? root = null)
    {
        var effectiveRoot = string.IsNullOrWhiteSpace(root) ? DefaultTsfRoot : root;
        return File.Exists(Path.Combine(effectiveRoot, TsfDll)) ||
            File.Exists(Path.Combine(effectiveRoot, "x86", TsfDll));
    }

    internal static bool NeedsTsfUpgrade(UpdateAssetInfo? asset, string? root = null)
    {
        if (asset == null || string.IsNullOrWhiteSpace(asset.Url)) return false;
        var effectiveRoot = string.IsNullOrWhiteSpace(root) ? DefaultTsfRoot : root;
        if (!HasInstalledTsf(effectiveRoot)) return false;
        return !TsfIsCurrent(effectiveRoot, asset);
    }

    private static bool MatchesDll(string path, string hash) =>
        File.Exists(path) && string.Equals(ComputeSha256(path), hash, StringComparison.OrdinalIgnoreCase);

    // An older host may strip the WOW64 hash even from a new package.
    // Only the verified ZIP can tell us that a release really is x64-only.
    internal static bool TsfIsCurrent(string root, UpdateAssetInfo asset) =>
        !string.IsNullOrEmpty(asset.TsfDllSha256) && !string.IsNullOrEmpty(asset.TsfX86DllSha256) &&
        MatchesDll(Path.Combine(root, TsfDll), asset.TsfDllSha256) &&
        MatchesDll(Path.Combine(root, "x86", TsfDll), asset.TsfX86DllSha256);

    internal static bool TsfNeedsInstall(string root, string folder, UpdateAssetInfo asset)
    {
        var dll = Path.Combine(folder, TsfDll);
        var wow = Path.Combine(folder, "x86", TsfDll);
        var manifest = Path.Combine(folder, "tsf-hashes.json");
        var common = Path.Combine(folder, "tsf_common.ps1");
        var dual = File.Exists(wow) || File.Exists(manifest) || File.Exists(common) || !string.IsNullOrEmpty(asset.TsfX86DllSha256);
        if (!File.Exists(Path.Combine(folder, "install_tsf.ps1")) || !File.Exists(dll) ||
            (dual && (!File.Exists(wow) || !File.Exists(common) || !File.Exists(manifest))))
            throw new InvalidDataException("TSF 更新包缺少组件。");

        var nativeHash = ComputeSha256(dll);
        var wowHash = dual ? ComputeSha256(wow) : "";
        static bool Same(string actual, string? expected) => actual.Equals(expected, StringComparison.OrdinalIgnoreCase);
        if ((!string.IsNullOrEmpty(asset.TsfDllSha256) && !Same(nativeHash, asset.TsfDllSha256)) ||
            (!string.IsNullOrEmpty(asset.TsfX86DllSha256) && !Same(wowHash, asset.TsfX86DllSha256)))
            throw new InvalidDataException("TSF 更新包不完整或组件校验失败。");
        if (dual)
        {
            var hashes = JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllBytes(manifest));
            if (hashes == null || !Same(nativeHash, hashes.GetValueOrDefault("x64")) ||
                !Same(wowHash, hashes.GetValueOrDefault("x86")))
                throw new InvalidDataException("TSF 组件与包内校验清单不一致。");
        }
        return !MatchesDll(Path.Combine(root, TsfDll), nativeHash) ||
            (dual && !MatchesDll(Path.Combine(root, "x86", TsfDll), wowHash));
    }

    private async Task UpdateInstalledTsfAsync(TypeFlowConfig config, UpdateAssetInfo? asset,
        bool confirmedHttp, Action<string>? onProgress, CancellationToken ct)
    {
        var root = DefaultTsfRoot;
        if (asset == null || !NeedsTsfUpgrade(asset, root)) return;

        var host = HostClient.ParseBaseUrl(config.HostUrl);
        if (!Uri.TryCreate(asset.Url, UriKind.Absolute, out var download) || !QuietAppUpdate.AllowedDownload(download, host, confirmedHttp) ||
            asset.Sha256.Length != 64 || !asset.Sha256.All(Uri.IsHexDigit))
            throw new InvalidDataException("TSF 更新包缺少可信下载地址或校验值。");
        var sameHost = host != null &&
            download.Scheme == host.Scheme && download.Authority == host.Authority;
        var workDir = Directory.CreateTempSubdirectory("TypeFlowUpdate_");
        try
        {
            onProgress?.Invoke("正在下载 TSF 输入法组件…");
            var zip = Path.Combine(workDir.FullName, "tsf.zip");
            await DownloadAndVerifyAsync(asset.Url, zip, asset.Sha256, sameHost ? config.AccessToken : "", ct);
            var folder = Path.Combine(workDir.FullName, "tsf");
            ZipFile.ExtractToDirectory(zip, folder);
            var script = Path.Combine(folder, "install_tsf.ps1");
            var dll = Path.Combine(folder, TsfDll);
            if (!TsfNeedsInstall(root, folder, asset)) return;
            onProgress?.Invoke("请确认管理员授权以更新 TSF 组件…");
            var start = new ProcessStartInfo(QuietAppUpdate.PowerShell)
            {
                UseShellExecute = true, Verb = "runas", WindowStyle = ProcessWindowStyle.Hidden
            };
            foreach (var arg in new[] { "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script, "-DllPath", dll })
                start.ArgumentList.Add(arg);
            ct.ThrowIfCancellationRequested();
            using var proc = Process.Start(start) ?? throw new InvalidOperationException("无法启动 TSF 安装程序。");
            // After UAC approval the elevated transaction owns the extracted
            // files until it commits or rolls back, even if the caller cancels.
            await proc.WaitForExitAsync();
            if (proc.ExitCode != 0) throw new InvalidOperationException("TSF 组件安装失败，已取消重启。");
        }
        finally
        {
            try { workDir.Delete(true); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    internal async Task DownloadAndVerifyAsync(string url, string destinationPath, string? expectedSha256, string hostAccessToken, CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        if (!string.IsNullOrWhiteSpace(hostAccessToken) &&
            url.Contains("/v1/updates/download/", StringComparison.OrdinalIgnoreCase))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", hostAccessToken);
        }
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        resp.EnsureSuccessStatusCode();

        await using (var src = await resp.Content.ReadAsStreamAsync(ct))
        await using (var dst = File.Create(destinationPath))
        {
            await src.CopyToAsync(dst, ct);
        }

        if (!string.IsNullOrWhiteSpace(expectedSha256))
        {
            var actual = ComputeSha256(destinationPath);
            if (!string.Equals(actual, expectedSha256.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                File.Delete(destinationPath);
                throw new InvalidOperationException($"更新包 SHA256 校验失败（期望 {expectedSha256[..Math.Min(12, expectedSha256.Length)]}，实际 {actual[..12]}）。");
            }
        }
    }

    private static string ComputeSha256(string filePath)
    {
        using var stream = File.OpenRead(filePath);
        var hash = SHA256.HashData(stream);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static int CompareSemVer(string a, string b)
    {
        static (int Major, int Minor, int Patch, int IsRelease, string Pre) Parse(string raw)
        {
            var clean = (raw ?? "").Trim().TrimStart('v', 'V');
            var pre = "";
            var dash = clean.IndexOf('-');
            if (dash >= 0)
            {
                pre = clean[(dash + 1)..];
                clean = clean[..dash];
            }
            var parts = clean.Split('.');
            int major = parts.Length > 0 && int.TryParse(parts[0], out var m0) ? m0 : 0;
            int minor = parts.Length > 1 && int.TryParse(parts[1], out var m1) ? m1 : 0;
            int patch = parts.Length > 2 && int.TryParse(parts[2], out var m2) ? m2 : 0;
            return (major, minor, patch, string.IsNullOrEmpty(pre) ? 1 : 0, pre);
        }

        var pa = Parse(a);
        var pb = Parse(b);
        if (pa.Major != pb.Major) return pa.Major.CompareTo(pb.Major);
        if (pa.Minor != pb.Minor) return pa.Minor.CompareTo(pb.Minor);
        if (pa.Patch != pb.Patch) return pa.Patch.CompareTo(pb.Patch);
        if (pa.IsRelease != pb.IsRelease) return pa.IsRelease.CompareTo(pb.IsRelease);
        return string.Compare(pa.Pre, pb.Pre, StringComparison.Ordinal);
    }
}
