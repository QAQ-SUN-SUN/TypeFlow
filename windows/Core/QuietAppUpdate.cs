using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Security.Principal;

namespace TypeFlow.Core;

internal sealed record QuietAppUpdate(string DirectoryPath, string Target, string OldHash, string NewHash)
{
    public static async Task<QuietAppUpdate?> PrepareAsync(TypeFlowConfig cfg, UpdateCheckResult update, CancellationToken ct)
    {
        var asset = update.AppExeAsset;
        var target = Environment.ProcessPath;
        if (!update.HasUpdate || UpdateManager.CompareSemVer(update.LatestVersion, UpdateManager.CurrentVersion) <= 0 ||
            target is null || !Path.GetFileName(target).Equals("TypeFlow.exe", StringComparison.OrdinalIgnoreCase) ||
            asset is null || asset.Sha256.Length != 64 || !asset.Sha256.All(Uri.IsHexDigit) ||
            !Uri.TryCreate(asset.Url, UriKind.Absolute, out var download) || !TrustedTransport(download))
            return null;

        Uri.TryCreate(cfg.HostUrl, UriKind.Absolute, out var host);
        if (update.Source != "github_direct" && (host is null || !TrustedTransport(host))) return null;
        using var identity = WindowsIdentity.GetCurrent();
        if (new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator)) return null;

        var folder = Path.Combine(Path.GetDirectoryName(target)!, ".typeflow-update-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            var exe = Path.Combine(folder, "TypeFlow.exe");
            var sameHost = host is not null && download.Scheme == host.Scheme && download.Authority == host.Authority;
            await UpdateManager.Shared.DownloadAndVerifyAsync(asset.Url, exe, asset.Sha256,
                sameHost ? cfg.AccessToken : "", ct).ConfigureAwait(false);
            ct.ThrowIfCancellationRequested();
            var version = FileVersionInfo.GetVersionInfo(exe).ProductVersion?.Split('+')[0];
            if (!string.Equals(version, update.LatestVersion.TrimStart('v', 'V'), StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("发布版本与程序版本不一致");
            using var source = typeof(QuietAppUpdate).Assembly.GetManifestResourceStream("TypeFlow.QuietUpdate.ps1")!;
            using (var script = File.Create(Path.Combine(folder, "apply.ps1"))) source.CopyTo(script);
            using var current = File.OpenRead(target);
            return new(folder, target, Convert.ToHexString(SHA256.HashData(current)), asset.Sha256);
        }
        catch
        {
            Directory.Delete(folder, true);
            throw;
        }
    }

    internal static bool TrustedTransport(Uri uri) =>
        uri.Scheme == Uri.UriSchemeHttps || (uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback);

    public void Discard()
    {
        try { Directory.Delete(DirectoryPath, true); } catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public void ApplyAfterExit()
    {
        var powershell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        var start = new ProcessStartInfo(powershell) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var arg in new[] { "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File", Path.Combine(DirectoryPath, "apply.ps1"),
            Environment.ProcessId.ToString(), Target, OldHash, NewHash }) start.ArgumentList.Add(arg);
        using var worker = Process.Start(start);
    }
}
