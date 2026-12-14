using System.Security.Cryptography;
using TypeFlow.Core;

internal static class SilentUpdateTests
{
    public static void Run()
    {
        TestSilentUpdateReadiness();
        TestTsfUpgradeDetection();
    }

    private static void TestSilentUpdateReadiness()
    {
        var now = new DateTime(2026, 12, 14, 12, 0, 0, DateTimeKind.Utc);
        var idleReady = now.AddSeconds(-SilentUpdateReadiness.IdleThresholdSeconds);
        var idleLong = now.AddSeconds(-(SilentUpdateReadiness.IdleThresholdSeconds + 60.0));
        var idleShort = now.AddSeconds(-(SilentUpdateReadiness.IdleThresholdSeconds - 0.1));

        var ready = new SilentUpdateReadiness(
            IsSilentUpdatesEnabled: true,
            HasPreparedUpdate: true,
            IsUpdating: false,
            IsComposing: false,
            HasOpenUIWindow: false,
            LastActivityUtc: idleReady);

        if (!ready.ShouldApplySilently(now))
            throw new Exception("Expected silent update to apply at exact idle threshold");
        if (!(ready with { LastActivityUtc = idleLong }).ShouldApplySilently(now))
            throw new Exception("Expected silent update to apply beyond idle threshold");

        if ((ready with { IsSilentUpdatesEnabled = false }).ShouldApplySilently(now))
            throw new Exception("Silent update applied while disabled");
        if ((ready with { HasPreparedUpdate = false }).ShouldApplySilently(now))
            throw new Exception("Silent update applied without prepared update");
        if ((ready with { IsUpdating = true }).ShouldApplySilently(now))
            throw new Exception("Silent update applied while already updating");
        if ((ready with { IsComposing = true }).ShouldApplySilently(now))
            throw new Exception("Silent update applied while composing");
        if ((ready with { HasOpenUIWindow = true }).ShouldApplySilently(now))
            throw new Exception("Silent update applied while UI window is open");
        if ((ready with { LastActivityUtc = idleShort }).ShouldApplySilently(now))
            throw new Exception("Silent update applied before idle threshold");
        if ((ready with { LastActivityUtc = now }).ShouldApplySilently(now))
            throw new Exception("Silent update applied at zero idle time");
    }

    private static void TestTsfUpgradeDetection()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-SilentUpdate-");
        try
        {
            var root = temp.CreateSubdirectory("ProgramFilesTypeFlow").FullName;
            if (UpdateManager.HasInstalledTsf(root))
                throw new Exception("Empty directory reported installed TSF");

            var emptyAsset = new UpdateAssetInfo
            {
                Url = "https://example.invalid/TypeFlow-Windows-TSF-x64.zip",
                TsfDllSha256 = "0000000000000000000000000000000000000000000000000000000000000000",
                TsfX86DllSha256 = "1111111111111111111111111111111111111111111111111111111111111111"
            };
            if (UpdateManager.NeedsTsfUpgrade(emptyAsset, root))
                throw new Exception("NeedsTsfUpgrade should be false when TSF is not installed");
            if (UpdateManager.NeedsTsfUpgrade(null, root))
                throw new Exception("NeedsTsfUpgrade should be false for null asset");

            var native = Path.Combine(root, "TypeFlowTSF.dll");
            var wow = Path.Combine(root, "x86", "TypeFlowTSF.dll");
            Directory.CreateDirectory(Path.GetDirectoryName(wow)!);
            File.WriteAllText(native, "tsf-x64-v1");
            File.WriteAllText(wow, "tsf-x86-v1");

            if (!UpdateManager.HasInstalledTsf(root))
                throw new Exception("HasInstalledTsf failed when DLLs exist");

            static string Hash(string path) => Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(path))).ToLowerInvariant();
            var x64Hash = Hash(native);
            var x86Hash = Hash(wow);

            var noUrlAsset = new UpdateAssetInfo { Url = "", TsfDllSha256 = x64Hash, TsfX86DllSha256 = x86Hash };
            if (UpdateManager.NeedsTsfUpgrade(noUrlAsset, root))
                throw new Exception("NeedsTsfUpgrade should be false when asset URL is empty");

            var matchingAsset = new UpdateAssetInfo
            {
                Url = "https://example.invalid/TypeFlow-Windows-TSF-x64.zip",
                TsfDllSha256 = x64Hash,
                TsfX86DllSha256 = x86Hash
            };
            if (UpdateManager.NeedsTsfUpgrade(matchingAsset, root))
                throw new Exception("Matching x64 + x86 DLL hashes should skip TSF upgrade / UAC");

            var changedX64 = new UpdateAssetInfo
            {
                Url = "https://example.invalid/TypeFlow-Windows-TSF-x64.zip",
                TsfDllSha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                TsfX86DllSha256 = x86Hash
            };
            if (!UpdateManager.NeedsTsfUpgrade(changedX64, root))
                throw new Exception("Changed x64 DLL hash should require TSF upgrade");

            var changedX86 = new UpdateAssetInfo
            {
                Url = "https://example.invalid/TypeFlow-Windows-TSF-x64.zip",
                TsfDllSha256 = x64Hash,
                TsfX86DllSha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
            };
            if (!UpdateManager.NeedsTsfUpgrade(changedX86, root))
                throw new Exception("Changed x86 DLL hash should require TSF upgrade");
        }
        finally
        {
            temp.Delete(true);
        }
    }
}
