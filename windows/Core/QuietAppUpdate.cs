using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Security.Principal;

namespace TypeFlow.Core;

internal readonly record struct SilentUpdateReadiness(
    bool IsSilentUpdatesEnabled,
    bool HasPreparedUpdate,
    bool IsUpdating,
    bool IsComposing,
    bool HasOpenUIWindow,
    DateTime LastActivityUtc)
{
    public const double IdleThresholdSeconds = 120.0;

    public bool ShouldApplySilently(DateTime nowUtc)
    {
        if (!IsSilentUpdatesEnabled || !HasPreparedUpdate || IsUpdating || IsComposing || HasOpenUIWindow)
            return false;
        return (nowUtc - LastActivityUtc).TotalSeconds >= IdleThresholdSeconds;
    }
}

internal sealed record QuietAppUpdate(string DirectoryPath, string Target, string OldHash, string NewHash)
{
    public static async Task<QuietAppUpdate?> PrepareAsync(TypeFlowConfig cfg, UpdateCheckResult update,
        CancellationToken ct, bool confirmedHttp = false)
    {
        var asset = update.AppExeAsset;
        var url = string.IsNullOrWhiteSpace(asset?.Url) ? update.DownloadUrl : asset.Url;
        var hash = string.IsNullOrWhiteSpace(asset?.Sha256) ? update.Sha256 : asset.Sha256;
        var target = Environment.ProcessPath;
        var host = HostClient.ParseBaseUrl(cfg.HostUrl);
        if (!update.HasUpdate || UpdateManager.CompareSemVer(update.LatestVersion, UpdateManager.CurrentVersion) <= 0 ||
            target is null || !Path.GetFileName(target).Equals("TypeFlow.exe", StringComparison.OrdinalIgnoreCase) ||
            hash.Length != 64 || !hash.All(Uri.IsHexDigit) ||
            !Uri.TryCreate(url, UriKind.Absolute, out var download) || !AllowedDownload(download, host, confirmedHttp))
            return null;

        if (update.Source != "github_direct" && (host is null || !AllowedDownload(host, host, confirmedHttp))) return null;
        using var identity = WindowsIdentity.GetCurrent();
        if (new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator)) return null;

        var folder = Path.Combine(Path.GetDirectoryName(target)!, ".typeflow-update-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var exe = Path.Combine(folder, "TypeFlow.exe");
            var sameHost = host is not null && download.Scheme == host.Scheme && download.Authority == host.Authority;
            await UpdateManager.Shared.DownloadAndVerifyAsync(url, exe, hash,
                sameHost ? cfg.AccessToken : "", ct).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            var version = FileVersionInfo.GetVersionInfo(exe).ProductVersion?.Split('+')[0];
            if (!string.Equals(version, update.LatestVersion.TrimStart('v', 'V'), StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("发布版本与程序版本不一致");
            using var source = typeof(QuietAppUpdate).Assembly.GetManifestResourceStream("TypeFlow.QuietUpdate.ps1")!;
            using (var script = File.Create(Path.Combine(folder, "apply.ps1"))) source.CopyTo(script);
            using var current = File.OpenRead(target);
            return new(folder, target, Convert.ToHexString(SHA256.HashData(current)), hash);
        }
        catch
        {
            Directory.Delete(folder, true);
            throw;
        }
    }

    internal static bool TrustedTransport(Uri uri) =>
        uri.Scheme == Uri.UriSchemeHttps || (uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback);

    internal static bool AllowedDownload(Uri download, Uri? host, bool confirmedHttp) =>
        TrustedTransport(download) || (confirmedHttp && host?.Scheme == Uri.UriSchemeHttp &&
            download.Scheme == host.Scheme && download.Authority == host.Authority);

    public void Discard()
    {
        try { Directory.Delete(DirectoryPath, true); } catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    internal static string PowerShell => Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");

    internal ProcessStartInfo WorkerStart(int parentId, bool restart)
    {
        var start = new ProcessStartInfo(PowerShell) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File", Path.Combine(DirectoryPath, "apply.ps1"),
            parentId.ToString(), Target, OldHash, NewHash }) start.ArgumentList.Add(arg);
        if (restart) start.ArgumentList.Add("-Restart");
        return start;
    }

    public void ApplyAfterExit(bool restart = false)
    {
        using var worker = Process.Start(WorkerStart(Environment.ProcessId, restart))
            ?? throw new InvalidOperationException("无法启动 TypeFlow 更新程序。");
    }
}
