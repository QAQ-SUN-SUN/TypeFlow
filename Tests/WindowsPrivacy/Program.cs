using System.Net;
using System.Net.Sockets;
using TypeFlow.Core;
using TypeFlow.Native;

TsfPackageTests.Run();
CandidatePlacementTests.Run();
var updateHost = QuietAppUpdate.UpdateHost("test.invalid:8788");
var localAsset = new Uri("http://test.invalid:8788/v1/updates/download/1");
if (QuietAppUpdate.AllowedDownload(localAsset, updateHost, false) ||
    !QuietAppUpdate.AllowedDownload(localAsset, updateHost, true) ||
    QuietAppUpdate.AllowedDownload(new Uri("http://elsewhere.invalid/download"), updateHost, true) ||
    !QuietAppUpdate.AllowedDownload(new Uri("https://github.com/"), updateHost, false))
    throw new Exception("Update transport or host confirmation failed");

if (LoginStartup.IsBackgroundLaunch([]) || LoginStartup.IsBackgroundLaunch(["--startup-test"]) ||
    !LoginStartup.IsBackgroundLaunch(["--startup"]) ||
    LoginStartup.CommandFor(@"C:\输入 法\TypeFlow.exe") != "\"C:\\输入 法\\TypeFlow.exe\" --startup")
    throw new Exception("Login launch must quote the executable and start in the tray only");
foreach (var invalid in new[] { "TypeFlow.exe", @"C:\dotnet\dotnet.exe", @"C:\" + new string('a', 245) + @"\TypeFlow.exe" })
{
    try
    {
        LoginStartup.CommandFor(invalid);
        throw new Exception("Invalid login command accepted");
    }
    catch (InvalidOperationException) { }
}

foreach (var terminal in new[] { "WindowsTerminal.exe", "wt", "powershell", "pwsh", "cmd", "wezterm-gui", "mintty", "conhost" })
{
    if (TypeFlow.Native.WindowsAppCategory.Classify(terminal) != "terminal" ||
        !TypeFlow.Native.WindowsAppCategory.IsDevelopmentApp(terminal, TypeFlow.Native.WindowsAppCategory.DefaultDevProcesses))
        throw new Exception($"Missing terminal {terminal}");
}
LearningCenterTests.Run();
CompatibilityDiagnosticsTests.Run();
await LocalInputTests.Run();
LearningTests.Run();
var queue = new List<System.Text.Json.JsonElement>();
for (int i = 0; i < 205; i++)
    LearningSyncManager.AppendBounded(queue, System.Text.Json.JsonSerializer.SerializeToElement(new { type = "commit", code = "ci", text = "词", rank = i }));
if (queue.Count != 200 || queue[0].GetProperty("rank").GetInt32() != 5 ||
    !LearningSyncManager.TextFields(queue[0]).Contains("词")) throw new Exception("Learning queue contract");
var previewTiming = new ClientTransformTiming(1);
previewTiming.RecordRequestSent(2);
previewTiming.RecordFirstCandidate(3);
var preview = new PausePreview.PreviewResult(Task.FromResult<HostStreamResult>(null!), "terminal", previewTiming);
if (preview.AppCategory != "terminal" || preview.Timing.Complete(4) == null)
    throw new Exception("Missing preview metadata");

string[] privateFields =
[
    "123456", "验证码 345678", "test@example.org", "13800138000", "4111 1111 1111 1111",
    "11010519491231002X", "望京路8号楼", "sk-0123456789abcdefghijkl", "aB1!eF3#gH5$jK7%", "密码：simple"
];
foreach (string literal in new[] { "WoMen", "GitHub", "TypeFlow", "MacBook" })
    if (PinyinDetector.Analyze(literal, []).IsHighConfidencePinyin) throw new Exception("Capitalized word was converted");
if (LocalPrivacyGate.IsSensitive("我们在 GitHub 上讨论 TypeFlow"))
    throw new Exception("Ordinary mixed text was blocked");
using var listener = new TcpListener(IPAddress.Loopback, 0);
listener.Start();
var config = TypeFlowConfig.CreateDefault();
config.HostUrl = $"http://{listener.LocalEndpoint}";
foreach (var field in privateFields)
{
    if (!LocalPrivacyGate.IsSensitive(field)) throw new Exception("Missed sensitive field");
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(1));
    try
    {
        await HostClient.Shared.StreamTransformAsync(field, TransformAction.Convert, config, null, timeout.Token);
        throw new Exception("Sensitive transform completed");
    }
    catch (HostClientException ex) when (ex.Message.Contains("隐私保护")) { }
    await HostClient.Shared.SendFeedbackAsync(config, "test", "switched", 1, "普通", field, "普通", timeout.Token);
    try
    {
        await HostClient.Shared.AddTerm(config, field, "ceshi", false);
        throw new Exception("Sensitive term sent");
    }
    catch (HostClientException ex) when (ex.Message.Contains("隐私保护")) { }
    if (listener.Pending()) throw new Exception("Sensitive text opened a network connection");
}
Console.WriteLine($"Blocked {privateFields.Length} sensitive transforms and feedback before connecting.");
