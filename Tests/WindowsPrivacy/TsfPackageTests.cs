using System.Security.Cryptography;
using TypeFlow.Core;

internal static class TsfPackageTests
{
    public static void Run()
    {
        var temp = Directory.CreateTempSubdirectory("TypeFlow-Tsf-");
        try
        {
            var installed = temp.CreateSubdirectory("installed").FullName;
            var package = temp.CreateSubdirectory("package").FullName;
            var native = Path.Combine(installed, "TypeFlowTSF.dll");
            var wow = Path.Combine(installed, "x86", "TypeFlowTSF.dll");
            var source = Path.Combine(package, "TypeFlowTSF.dll");
            var sourceWow = Path.Combine(package, "x86", "TypeFlowTSF.dll");
            Directory.CreateDirectory(Path.GetDirectoryName(wow)!);
            Directory.CreateDirectory(Path.GetDirectoryName(sourceWow)!);
            File.WriteAllText(Path.Combine(package, "install_tsf.ps1"), "");
            File.WriteAllText(source, "x64");
            File.Copy(source, native);
            static string Hash(string path) => Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(path)));
            var asset = new UpdateAssetInfo { TsfDllSha256 = Hash(native) };
            bool Skip() => UpdateManager.TsfIsCurrent(installed, asset);
            bool Install() => UpdateManager.TsfNeedsInstall(installed, package, asset);
            if (Skip() || Install()) throw new Exception("Legacy package should be inspected without elevation");

            File.WriteAllText(Path.Combine(package, "tsf_common.ps1"), "");
            File.WriteAllText(sourceWow, "x86");
            File.WriteAllText(Path.Combine(package, "tsf-hashes.json"),
                System.Text.Json.JsonSerializer.Serialize(new { x64 = Hash(source), x86 = Hash(sourceWow) }));
            if (Skip() || !Install()) throw new Exception("Older host must not suppress WOW64 install");
            asset.TsfX86DllSha256 = Hash(sourceWow);
            if (Skip() || !Install()) throw new Exception("Missing WOW64 DLL was skipped");
            File.WriteAllText(wow, "outdated");
            if (Skip() || !Install()) throw new Exception("WOW64-only update was skipped");
            File.Copy(sourceWow, wow, true);
            if (!Skip() || Install()) throw new Exception("Unchanged dual install should be skipped");
            File.WriteAllText(sourceWow, "tampered");
            try { Install(); throw new Exception("Bad WOW64 hash accepted"); }
            catch (InvalidDataException) { }
            asset.TsfX86DllSha256 = "";
            try { Install(); throw new Exception("Older host bypassed package hash"); }
            catch (InvalidDataException) { }
            File.Delete(sourceWow);
            try { Install(); throw new Exception("Missing WOW64 package DLL accepted"); }
            catch (InvalidDataException) { }
        }
        finally { temp.Delete(true); }
    }
}
