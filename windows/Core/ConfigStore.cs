using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TypeFlow.Core;

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum TransformAction
{
    Convert,
    Polish,
    Translate
}

public static class TransformActionExtensions
{
    public static string GetTitle(this TransformAction action) => action switch
    {
        TransformAction.Convert => "拼音转换",
        TransformAction.Polish => "智能润色",
        TransformAction.Translate => "中英互译",
        _ => "转换"
    };

    public static string ToApiName(this TransformAction action) => action switch
    {
        TransformAction.Convert => "convert",
        TransformAction.Polish => "polish",
        TransformAction.Translate => "translate",
        _ => "convert"
    };
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum HotkeyOption
{
    AltEnter,
    ShiftEnter,
    CtrlEnter,
    AltSpace,
    CtrlBacktick
}

public static class HotkeyOptionExtensions
{
    public static string GetDisplayName(this HotkeyOption opt) => opt switch
    {
        HotkeyOption.AltEnter => "Alt + Enter",
        HotkeyOption.ShiftEnter => "Shift + Enter",
        HotkeyOption.CtrlEnter => "Ctrl + Enter",
        HotkeyOption.AltSpace => "Alt + Space",
        HotkeyOption.CtrlBacktick => "Ctrl + `",
        _ => opt.ToString()
    };
}

public static class PinyinSchemes
{
    public const string Quanpin = "quanpin";
    public const string Flypy = "flypy";
    public const string Ziranma = "ziranma";
    public const string Mspy = "mspy";
    public const string Sogou = "sogou";

    public static readonly IReadOnlyList<KeyValuePair<string, string>> All =
    [
        new KeyValuePair<string, string>(Quanpin, "全拼"),
        new KeyValuePair<string, string>(Flypy, "小鹤双拼"),
        new KeyValuePair<string, string>(Ziranma, "自然码双拼"),
        new KeyValuePair<string, string>(Mspy, "微软双拼"),
        new KeyValuePair<string, string>(Sogou, "搜狗双拼")
    ];

    public static string Normalize(string? scheme) => (scheme ?? "").Trim().ToLowerInvariant() switch
    {
        Flypy => Flypy,
        Ziranma => Ziranma,
        Mspy => Mspy,
        Sogou => Sogou,
        _ => Quanpin
    };

    public static string GetDisplayName(string? scheme) => Normalize(scheme) switch
    {
        Flypy => "小鹤双拼",
        Ziranma => "自然码双拼",
        Mspy => "微软双拼",
        Sogou => "搜狗双拼",
        _ => "全拼"
    };
}

public sealed class RemoteProfileInfo
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = "";

    [JsonPropertyName("name")]
    public string Name { get; set; } = "";

    [JsonPropertyName("provider")]
    public string Provider { get; set; } = "openai";

    [JsonPropertyName("model")]
    public string Model { get; set; } = "";

    [JsonPropertyName("configured")]
    public bool Configured { get; set; }

    public override string ToString() => string.IsNullOrEmpty(Model) ? Name : $"{Name} ({Model})";
}

public sealed class TypeFlowConfig
{
    public string HostUrl { get; set; } = "http://127.0.0.1:8765";
    public string AccessToken { get; set; } = "";
    public string SelectedProfileId { get; set; } = "";
    public List<RemoteProfileInfo> CachedProfiles { get; set; } = [];

    public HotkeyOption ConvertHotkey { get; set; } = HotkeyOption.AltEnter;
    public bool EnableCapsLockTrigger { get; set; } = true;
    public bool EnableCapsLockDoubleTapAction { get; set; } = false;
    public bool EnableDoubleTapRightShift { get; set; } = true;
    public bool EnableLocalRime { get; set; } = true;
    public string PinyinScheme { get; set; } = PinyinSchemes.Quanpin;
    public bool StrictPinyin { get; set; }
    public bool FuzzyZhChSh { get; set; } = true;
    public bool FuzzyNasal { get; set; } = true;
    public bool FuzzyLN { get; set; } = false;
    public bool FuzzyFH { get; set; } = false;
    public bool FuzzyRL { get; set; } = false;
    public bool FuzzyIangUang { get; set; } = false;
    public bool EnableEmojiSuggestions { get; set; } = true;
    public bool EnableNextWordPrediction { get; set; } = true;
    public bool EnableAutoPairPunctuation { get; set; } = true;
    public bool ProgrammerPunctuation { get; set; }
    // Existing EnableLearning represented combined consent. Keep local learning only
    // on upgrade. Upload now includes new correction signals and needs an explicit opt-in.
    public bool EnableLearning { get; set; }
    public bool EnableLearningUpload { get; set; }
    public bool EnableAiFeedback { get; set; }
    public string NoLearningApps { get; set; } = "";
    public string NoLearningTerms { get; set; } = "";
    // Invalidates in-flight work even if consent is switched off and back on.
    [JsonIgnore] internal long LearningRevision { get; set; }
    internal (string, string, bool, bool, bool, string, string) LearningSettings =>
        (HostUrl, AccessToken, EnableLearning, EnableLearningUpload, EnableAiFeedback, NoLearningApps, NoLearningTerms);
    public bool EnableAutoLexiconSync { get; set; }
    public bool EnableClipboardSync { get; set; } = true;
    public bool DisableAutoTriggerInDevApps { get; set; } = true;
    public bool EnableAutoAsciiForDevApps { get; set; } = true;
    public string DevProcesses { get; set; } = TypeFlow.Native.WindowsAppCategory.DefaultDevProcesses;
    public Dictionary<string, bool> AppAsciiModes { get; set; } = new();
    public bool EnablePausePreview { get; set; }
    public bool EnableAutoPauseTrigger { get; set; } = false;
    public int AutoPauseDelayMs { get; set; } = 500;
    public bool EnableAutoBoundaryTrigger { get; set; } = false;
    public bool PreserveColloquial { get; set; } = true;
    public bool SuppressTrailingPeriod { get; set; } = true;
    public bool AddCjkSpacing { get; set; } = true;
    public bool EnglishAutoCapitalize { get; set; } = true;
    public bool EnglishAutoSpace { get; set; } = true;
    public bool EnableMultiCandidates { get; set; } = true;
    public double CandidateAutoHideSeconds { get; set; } = 4.5;
    public bool IsEnabled { get; set; } = true;
    public bool AutoCheckUpdates { get; set; } = true;
    public bool SilentAppUpdates { get; set; }
    public string UpdateChannel { get; set; } = "stable";
    public string UpdateRepo { get; set; } = "QAQ-SUN-SUN/TypeFlow";
    public List<string> ProtectedTerms { get; set; } = [];

    public static List<string> DefaultProtectedTerms() =>
    [
        "API", "SDK", "Git", "PR", "Docker", "Kubernetes", "Swift", "Python", "C#",
        "React", "TypeScript", "JavaScript", "JSON", "YAML", "SQL", "LLM",
        "Claude", "Gemini", "OpenAI", "macOS", "iOS", "Windows", "Xcode", "HTTP", "URL",
        "SSH", "CLI", "MCP", "Bug", "Issue", "Commit", "Branch", "Merge"
    ];

    public static TypeFlowConfig CreateDefault() => new()
    {
        HostUrl = "http://127.0.0.1:8765",
        AccessToken = "",
        SelectedProfileId = "",
        CachedProfiles = [],
        ConvertHotkey = HotkeyOption.AltEnter,
        EnableCapsLockTrigger = true,
        EnableCapsLockDoubleTapAction = false,
        EnableDoubleTapRightShift = true,
        EnableLocalRime = true,
        PinyinScheme = PinyinSchemes.Quanpin,
        StrictPinyin = false,
        FuzzyZhChSh = true,
        FuzzyNasal = true,
        FuzzyLN = false,
        FuzzyFH = false,
        FuzzyRL = false,
        FuzzyIangUang = false,
        EnableEmojiSuggestions = true,
        EnableNextWordPrediction = true,
        EnableAutoPairPunctuation = true,
        EnableClipboardSync = true,
        EnableAutoPauseTrigger = false,
        AutoPauseDelayMs = 500,
        EnableAutoBoundaryTrigger = false,
        PreserveColloquial = true,
        SuppressTrailingPeriod = true,
        AddCjkSpacing = true,
        EnglishAutoCapitalize = true,
        EnglishAutoSpace = true,
        EnableMultiCandidates = true,
        CandidateAutoHideSeconds = 4.5,
        IsEnabled = true,
        AutoCheckUpdates = true,
        UpdateChannel = "stable",
        UpdateRepo = "QAQ-SUN-SUN/TypeFlow",
        ProtectedTerms = DefaultProtectedTerms()
    };

    public TypeFlowConfig Clone() => new()
    {
        HostUrl = HostUrl,
        AccessToken = AccessToken,
        SelectedProfileId = SelectedProfileId,
        CachedProfiles = CachedProfiles.Select(p => new RemoteProfileInfo
        {
            Id = p.Id,
            Name = p.Name,
            Provider = p.Provider,
            Model = p.Model,
            Configured = p.Configured
        }).ToList(),
        ConvertHotkey = ConvertHotkey,
        EnableCapsLockTrigger = EnableCapsLockTrigger,
        EnableCapsLockDoubleTapAction = EnableCapsLockDoubleTapAction,
        EnableDoubleTapRightShift = EnableDoubleTapRightShift,
        EnableLocalRime = EnableLocalRime,
        PinyinScheme = PinyinSchemes.Normalize(PinyinScheme),
        StrictPinyin = StrictPinyin,
        FuzzyZhChSh = FuzzyZhChSh,
        FuzzyNasal = FuzzyNasal,
        FuzzyLN = FuzzyLN,
        FuzzyFH = FuzzyFH,
        FuzzyRL = FuzzyRL,
        FuzzyIangUang = FuzzyIangUang,
        EnableEmojiSuggestions = EnableEmojiSuggestions,
        EnableNextWordPrediction = EnableNextWordPrediction,
        EnableAutoPairPunctuation = EnableAutoPairPunctuation,
        ProgrammerPunctuation = ProgrammerPunctuation,
        EnableLearning = EnableLearning,
        EnableLearningUpload = EnableLearningUpload,
        EnableAiFeedback = EnableAiFeedback,
        NoLearningApps = NoLearningApps,
        NoLearningTerms = NoLearningTerms,
        LearningRevision = LearningRevision,
        EnableAutoLexiconSync = EnableAutoLexiconSync,
        EnableClipboardSync = EnableClipboardSync,
        DisableAutoTriggerInDevApps = DisableAutoTriggerInDevApps,
        EnableAutoAsciiForDevApps = EnableAutoAsciiForDevApps,
        DevProcesses = DevProcesses,
        AppAsciiModes = new(AppAsciiModes),
        EnablePausePreview = EnablePausePreview,
        EnableAutoPauseTrigger = EnableAutoPauseTrigger,
        AutoPauseDelayMs = Math.Clamp(AutoPauseDelayMs, 250, 1500),
        EnableAutoBoundaryTrigger = EnableAutoBoundaryTrigger,
        PreserveColloquial = PreserveColloquial,
        SuppressTrailingPeriod = SuppressTrailingPeriod,
        AddCjkSpacing = AddCjkSpacing,
        EnglishAutoCapitalize = EnglishAutoCapitalize,
        EnglishAutoSpace = EnglishAutoSpace,
        EnableMultiCandidates = EnableMultiCandidates,
        CandidateAutoHideSeconds = CandidateAutoHideSeconds,
        IsEnabled = IsEnabled,
        AutoCheckUpdates = AutoCheckUpdates,
        SilentAppUpdates = SilentAppUpdates,
        UpdateChannel = string.IsNullOrWhiteSpace(UpdateChannel) ? "stable" : UpdateChannel,
        UpdateRepo = string.IsNullOrWhiteSpace(UpdateRepo) ? "QAQ-SUN-SUN/TypeFlow" : UpdateRepo,
        ProtectedTerms = [.. ProtectedTerms]
    };

    public string GetActiveProfileDisplayName()
    {
        var match = CachedProfiles.FirstOrDefault(p => p.Id == SelectedProfileId);
        if (match != null) return match.Name;
        return string.IsNullOrEmpty(SelectedProfileId) ? "主机默认模型" : SelectedProfileId;
    }
}

public sealed class ConfigStore
{
    public static ConfigStore Shared { get; } = new();

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true
    };

    private readonly string _configPath;
    private readonly object _lock = new();

    public TypeFlowConfig Config { get; private set; }
    public event Action? ConfigChanged;

    private ConfigStore()
    {
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var dir = Path.Combine(appData, "TypeFlow");
        Directory.CreateDirectory(dir);
        _configPath = Path.Combine(dir, "config.json");
        Config = Load();
    }

    private TypeFlowConfig Load()
    {
        try
        {
            if (File.Exists(_configPath))
            {
                var json = File.ReadAllText(_configPath);
                var decoded = JsonSerializer.Deserialize<TypeFlowConfig>(json, JsonOptions);
                if (decoded != null)
                {
                    decoded.ProtectedTerms ??= TypeFlowConfig.DefaultProtectedTerms();
                    decoded.CachedProfiles ??= [];
                    decoded.PinyinScheme = PinyinSchemes.Normalize(decoded.PinyinScheme);
                    decoded.AutoPauseDelayMs = Math.Clamp(decoded.AutoPauseDelayMs, 250, 1500);
                    return decoded;
                }
            }
        }
        catch
        {
            // Fallback to default config
        }

        var fallback = TypeFlowConfig.CreateDefault();
        SaveInternal(fallback);
        return fallback;
    }

    public void Update(Action<TypeFlowConfig> mutator)
    {
        lock (_lock)
        {
            var learning = Config.LearningSettings;
            mutator(Config);
            if (learning != Config.LearningSettings) Config.LearningRevision++;
            SaveInternal(Config);
        }
        ConfigChanged?.Invoke();
    }

    public string ExportJson()
    {
        lock (_lock)
        {
            return JsonSerializer.Serialize(Config, JsonOptions);
        }
    }

    private void SaveInternal(TypeFlowConfig cfg)
    {
        try
        {
            var json = JsonSerializer.Serialize(cfg, JsonOptions);
            File.WriteAllText(_configPath, json);
        }
        catch
        {
            // Ignore disk write error
        }
    }
}
