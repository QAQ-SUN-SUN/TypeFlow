using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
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

public sealed class UpdateApplyResult
{
    public bool AppReplacedAndRestarting { get; init; }
    public bool TsfUpdated { get; init; }
    public string Message { get; init; } = "";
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
            return v != null ? $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}" : "0.4.0";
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
        if (!string.IsNullOrWhiteSpace(config.HostUrl) &&
            (!trustedManifestOnly || (Uri.TryCreate(config.HostUrl, UriKind.Absolute, out var host) &&
                QuietAppUpdate.TrustedTransport(host))))
        {
            try
            {
                var baseUrl = config.HostUrl.Trim().TrimEnd('/');
                if (!baseUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
                    !baseUrl.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                {
                    baseUrl = "http://" + baseUrl;
                }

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
                    tsfAsset = new UpdateAssetInfo { Name = name, Url = dl, Size = size };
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

    public async Task<UpdateApplyResult> ApplyUpdateAsync(
        UpdateCheckResult update,
        Action<string>? onProgress = null,
        CancellationToken ct = default)
    {
        var hostToken = ConfigStore.Shared.Config.AccessToken?.Trim() ?? "";
        var workDir = Path.Combine(Path.GetTempPath(), $"TypeFlowUpdate_{Guid.NewGuid():N}");
        Directory.CreateDirectory(workDir);

        var tsfUpdated = false;

        // 1. 如包含 TSF 包且本地已安装的 TSF DLL 哈希不一致，下载并调起 UAC 热替换
        var tsfAsset = update.TsfPackageAsset;
        if (tsfAsset != null && !string.IsNullOrWhiteSpace(tsfAsset.Url))
        {
            var installedTsfPath = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                "TypeFlow",
                "TypeFlowTSF.dll");

            var needTsfUpdate = !File.Exists(installedTsfPath);
            if (!needTsfUpdate && !string.IsNullOrWhiteSpace(tsfAsset.TsfDllSha256))
            {
                var localHash = ComputeSha256(installedTsfPath);
                needTsfUpdate = !string.Equals(localHash, tsfAsset.TsfDllSha256, StringComparison.OrdinalIgnoreCase);
            }

            if (needTsfUpdate)
            {
                onProgress?.Invoke("正在下载 TSF 输入法组件…");
                var tsfZipPath = Path.Combine(workDir, "TypeFlow-Windows-TSF-x64.zip");
                await DownloadAndVerifyAsync(tsfAsset.Url, tsfZipPath, tsfAsset.Sha256, hostToken, ct);

                var tsfExtractDir = Path.Combine(workDir, "tsf");
                ZipFile.ExtractToDirectory(tsfZipPath, tsfExtractDir, overwriteFiles: true);
                var installScript = Path.Combine(tsfExtractDir, "install_tsf.ps1");
                var dllPath = Path.Combine(tsfExtractDir, "TypeFlowTSF.dll");

                if (File.Exists(installScript) && File.Exists(dllPath))
                {
                    onProgress?.Invoke("请在弹出的管理员授权框中确认以更新 TSF 输入法组件…");
                    var psi = new ProcessStartInfo
                    {
                        FileName = "powershell.exe",
                        Arguments = $"-NoProfile -ExecutionPolicy Bypass -File \"{installScript}\" -DllPath \"{dllPath}\"",
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    using var proc = Process.Start(psi);
                    if (proc != null)
                    {
                        await proc.WaitForExitAsync(ct);
                        tsfUpdated = proc.ExitCode == 0;
                    }
                }
            }
        }

        // 2. 下载并安排 TypeFlow.exe 自替换 + 自动重启
        var exeUrl = !string.IsNullOrWhiteSpace(update.AppExeAsset?.Url)
            ? update.AppExeAsset!.Url
            : update.DownloadUrl;
        var exeSha = !string.IsNullOrWhiteSpace(update.AppExeAsset?.Sha256)
            ? update.AppExeAsset!.Sha256
            : update.Sha256;

        var currentExe = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(exeUrl) || string.IsNullOrWhiteSpace(currentExe) || !File.Exists(currentExe))
        {
            return new UpdateApplyResult
            {
                AppReplacedAndRestarting = false,
                TsfUpdated = tsfUpdated,
                Message = tsfUpdated
                    ? "TSF 组件已更新；未找到可执行文件直链，请从 Release 页面手动下载。"
                    : "当前 Release 未提供可自动安装的 Windows EXE 资产。"
            };
        }

        onProgress?.Invoke("正在下载新版 TypeFlow.exe…");
        var stagedExe = Path.Combine(workDir, "TypeFlow.exe");
        await DownloadAndVerifyAsync(exeUrl, stagedExe, exeSha, hostToken, ct);

        onProgress?.Invoke("校验通过，正在启动自动替换并重启…");
        var scriptPath = Path.Combine(workDir, "apply_update.ps1");
        var pid = Environment.ProcessId;
        var psScript = $@"
$ErrorActionPreference = 'Stop'
$targetPid = {pid}
$sourceExe = '{EscapeSingleQuote(stagedExe)}'
$targetExe = '{EscapeSingleQuote(currentExe)}'
$backupExe = '{EscapeSingleQuote(currentExe + ".bak")}'
$workDir = '{EscapeSingleQuote(workDir)}'

for ($i = 0; $i -lt 40; $i++) {{
    if (-not (Get-Process -Id $targetPid -ErrorAction SilentlyContinue)) {{ break }}
    Start-Sleep -Milliseconds 250
}}

if (Test-Path -LiteralPath $targetExe) {{
    Copy-Item -LiteralPath $targetExe -Destination $backupExe -Force -ErrorAction SilentlyContinue
}}

Copy-Item -LiteralPath $sourceExe -Destination $targetExe -Force
Start-Process -FilePath $targetExe
Start-Sleep -Seconds 2
Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
";
        await File.WriteAllTextAsync(scriptPath, psScript, new UTF8Encoding(false), ct);

        Process.Start(new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = $"-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"{scriptPath}\"",
            UseShellExecute = false,
            CreateNoWindow = true
        });

        return new UpdateApplyResult
        {
            AppReplacedAndRestarting = true,
            TsfUpdated = tsfUpdated,
            Message = "已开始替换新版 TypeFlow.exe 并自动重启。"
        };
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

    private static string EscapeSingleQuote(string input) => input.Replace("'", "''");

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
