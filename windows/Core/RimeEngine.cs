using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

namespace TypeFlow.Core;

internal readonly record struct RimeSchemaOptions(
    string PinyinScheme,
    bool StrictPinyin,
    bool FuzzyZhChSh,
    bool FuzzyNasal,
    bool FuzzyLN,
    bool FuzzyFH,
    bool FuzzyRL,
    bool FuzzyIangUang)
{
    internal static RimeSchemaOptions Default => new(
        PinyinSchemes.Quanpin,
        false,
        FuzzyZhChSh: true,
        FuzzyNasal: true,
        FuzzyLN: false,
        FuzzyFH: false,
        FuzzyRL: false,
        FuzzyIangUang: false);

    internal static RimeSchemaOptions FromConfig(TypeFlowConfig c) => new(
        PinyinSchemes.Normalize(c.PinyinScheme),
        c.StrictPinyin,
        c.FuzzyZhChSh,
        c.FuzzyNasal,
        c.FuzzyLN,
        c.FuzzyFH,
        c.FuzzyRL,
        c.FuzzyIangUang);
}

internal sealed class RimeEngine : IDisposable
{
    internal static readonly RimeEngine Shared = new();
    internal sealed record Output(string Preedit, string Commit, string[] Items, int Page, int Highlight, int PageSize = 5);
    private readonly object gate = new();
    private readonly string[] roots;
    private readonly string templates, user;
    private readonly Func<RimeSchemaOptions> schemaOptions;
    internal RimeEngine(string[]? roots = null, string? user = null, string? templates = null,
        Func<bool>? strictPinyin = null, Func<RimeSchemaOptions>? schemaOptions = null)
    {
        if (schemaOptions != null) this.schemaOptions = schemaOptions;
        else if (strictPinyin != null) this.schemaOptions = () => RimeSchemaOptions.Default with { StrictPinyin = strictPinyin() };
        else this.schemaOptions = () => RimeSchemaOptions.FromConfig(ConfigStore.Shared.Config);
        var app = AppContext.BaseDirectory;
        this.roots = roots ?? [app, Path.Combine(app, "rime"), Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "TypeFlow", "rime"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "TypeFlow")];
        this.user = user ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "TypeFlow", "rime", "user");
        this.templates = templates ?? Path.Combine(app, "rime");
    }
    private nint library, api;
    private nuint session;
    private bool? asciiPunctuation;
    private bool initialized, pending, busy, disposed;
    internal volatile bool Ready;
    internal volatile string Status = "尚未启用";
    internal event Action? Changed;

    // Stable rime_api.h prefix. data_size excludes the leading int and includes padding.
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    private struct Traits
    {
        public int size;
        public nint shared, user;
        public nint name, code, version;
        public nint app;
        public nint modules;
        public int level;
        public nint log, compiled, staging;
    }
    [StructLayout(LayoutKind.Sequential)] private struct Composition { public int length, cursor, start, end; public nint preedit; }
    [StructLayout(LayoutKind.Sequential)] private struct Menu { public int size, page, last, highlight, count; public nint items, keys; }
    [StructLayout(LayoutKind.Sequential)] private struct Context { public int size; public Composition comp; public Menu menu; public nint preview, labels; }
    [StructLayout(LayoutKind.Sequential)] private struct Commit { public int size; public nint text; }
    private delegate nint GetApi();
    private delegate void Init(ref Traits traits);
    private delegate void Done();
    private delegate int DeployConfig([MarshalAs(UnmanagedType.LPUTF8Str)] string name, [MarshalAs(UnmanagedType.LPUTF8Str)] string versionKey);
    private delegate int DeploySchema([MarshalAs(UnmanagedType.LPUTF8Str)] string path);
    private delegate nuint Create();
    private delegate int Destroy(nuint id);
    private delegate void Clear(nuint id);
    private delegate void SetOption(nuint id, [MarshalAs(UnmanagedType.LPUTF8Str)] string option, int enabled);
    private delegate int Process(nuint id, int key, int mask);
    private delegate int ReadContext(nuint id, ref Context value);
    private delegate int ReadCommit(nuint id, ref Commit value);
    private delegate int FreeCommit(ref Commit value);
    private delegate int FreeContext(ref Context value);
    private delegate int SelectSchema(nuint id, [MarshalAs(UnmanagedType.LPUTF8Str)] string schema);
    private readonly Dictionary<int, Delegate> functions = [];
    private readonly List<nint> strings = [];
    private nint Utf8(string text) { var p = Marshal.StringToCoTaskMemUTF8(text); strings.Add(p); return p; }
    private T Fn<T>(int slot) where T : Delegate
    {
        if (functions.TryGetValue(slot, out var function)) return (T)function;
        var offset = (slot + 1) * IntPtr.Size;
        if (Marshal.ReadInt32(api) + sizeof(int) < offset + IntPtr.Size) throw new InvalidDataException("Rime API 版本不兼容");
        var pointer = Marshal.ReadIntPtr(api, offset);
        if (pointer == 0) throw new InvalidDataException("Rime API 缺少函数");
        var result = Marshal.GetDelegateForFunctionPointer<T>(pointer);
        functions.Add(slot, result);
        return result;
    }
    internal static string PrepareSchema(string schema, bool strict, string patch) =>
        PrepareSchema(schema, RimeSchemaOptions.Default with { StrictPinyin = strict }, patch);

    internal static string PrepareSchema(string schema, RimeSchemaOptions options, string patch)
    {
        string scheme = PinyinSchemes.Normalize(options.PinyinScheme);
        int end = schema.IndexOf("# 主翻译器", StringComparison.Ordinal);
        if (end < 0) return schema;

        if (scheme != PinyinSchemes.Quanpin)
        {
            int algebraStart = schema.IndexOf("  algebra:", StringComparison.Ordinal);
            if (algebraStart < 0 || algebraStart > end) return schema;
            string prefix = schema[..algebraStart];
            if (scheme is PinyinSchemes.Mspy or PinyinSchemes.Sogou)
            {
                prefix = Regex.Replace(
                    prefix,
                    @"(?m)^(  alphabet:[ \t]*[^\r\n;\s]+)([ \t]*\r?)$",
                    "$1;$2");
            }
            var rules = DoublePinyinAlgebra(scheme);
            var block = "  algebra:\n" + string.Join("\n", rules.Select(r => "    - " + r)) + "\n\n";
            return prefix + block + schema[end..];
        }

        int start = schema.IndexOf("    # 常见盲打", StringComparison.Ordinal);
        if (start < 0 || end < start) return schema;
        if (options.StrictPinyin) return schema.Remove(start, end - start);

        int fuzzyStart = schema.IndexOf("    # 常见前后鼻音", start, StringComparison.Ordinal);
        if (fuzzyStart < 0 || fuzzyStart > end) fuzzyStart = end;

        string head = schema[..fuzzyStart];
        if (!options.FuzzyNasal)
        {
            head = Regex.Replace(head, @"(?m)^    - derive/ong\$/on/[ \t]*\r?\n?", "");
        }

        var extra = new List<string>();
        if (options.FuzzyZhChSh)
        {
            extra.Add("    - derive/^([zcs])h/$1/");
            extra.Add("    - derive/^([zcs])([^h])/$1h$2/");
        }
        if (options.FuzzyNasal)
        {
            extra.Add("    - derive/([ei])n$/$1ng/");
            extra.Add("    - derive/([ei])ng$/$1n/");
            extra.Add("    - derive/^an$/ang/");
            extra.Add("    - derive/^ang$/an/");
            extra.Add("    - derive/([^iu])an$/$1ang/");
            extra.Add("    - derive/([^iu])ang$/$1an/");
            if (!head.Contains("derive/ong$/on/", StringComparison.Ordinal))
                extra.Add("    - derive/ong$/on/");
        }
        if (options.FuzzyLN)
        {
            extra.Add("    - derive/^l/n/");
            extra.Add("    - derive/^n/l/");
        }
        if (options.FuzzyFH)
        {
            extra.Add("    - derive/^f/h/");
            extra.Add("    - derive/^h/f/");
        }
        if (options.FuzzyRL)
        {
            extra.Add("    - derive/^r/l/");
            extra.Add("    - derive/^l/r/");
        }
        if (options.FuzzyIangUang)
        {
            extra.Add("    - derive/([iu])an$/$1ang/");
            extra.Add("    - derive/([iu])ang$/$1an/");
        }

        var patchRules = patch.Split('\n')
            .Select(x => x.TrimEnd('\r'))
            .Where(x => Regex.IsMatch(x, @"^    - derive/[a-z]+\$?/[a-z]+/$"));
        extra.AddRange(patchRules);

        string injected = extra.Count > 0 ? string.Join("\n", extra) + "\n\n" : "\n";
        return head + injected + schema[end..];
    }

    private static string[] DoublePinyinAlgebra(string scheme) => scheme switch
    {
        PinyinSchemes.Flypy =>
        [
            "erase/^xx$/",
            "derive/^([jqxy])u$/$1v/",
            "xform/^([aoe])(ng)?$/$1$1$2/",
            "xform/iu$/Q/",
            "xform/(.)ei$/$1W/",
            "xform/uan$/R/",
            "xform/[uv]e$/T/",
            "xform/un$/Y/",
            "xform/^sh/U/",
            "xform/^ch/I/",
            "xform/^zh/V/",
            "xform/uo$/O/",
            "xform/ie$/P/",
            "xform/(.)i?ong$/$1S/",
            "xform/ing$|uai$/K/",
            "xform/(.)ai$/$1D/",
            "xform/(.)en$/$1F/",
            "xform/(.)eng$/$1G/",
            "xform/[iu]ang$/L/",
            "xform/(.)ang$/$1H/",
            "xform/ian$/M/",
            "xform/(.)an$/$1J/",
            "xform/(.)ou$/$1Z/",
            "xform/[iu]a$/X/",
            "xform/iao$/N/",
            "xform/(.)ao$/$1C/",
            "xform/ui$/V/",
            "xform/in$/B/",
            "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
        ],
        PinyinSchemes.Ziranma =>
        [
            "erase/^xx$/",
            "derive/^([jqxy])u$/$1v/",
            "xform/^([aoe])(ng)?$/$1$1$2/",
            "xform/iu$/Q/",
            "xform/[iu]a$/W/",
            "xform/[uv]an$/R/",
            "xform/[uv]e$/T/",
            "xform/ing$|uai$/Y/",
            "xform/^sh/U/",
            "xform/^ch/I/",
            "xform/^zh/V/",
            "xform/uo$/O/",
            "xform/[uv]n$/P/",
            "xform/(.)i?ong$/$1S/",
            "xform/[iu]ang$/D/",
            "xform/(.)en$/$1F/",
            "xform/(.)eng$/$1G/",
            "xform/(.)ang$/$1H/",
            "xform/ian$/M/",
            "xform/(.)an$/$1J/",
            "xform/iao$/C/",
            "xform/(.)ao$/$1K/",
            "xform/(.)ai$/$1L/",
            "xform/(.)ei$/$1Z/",
            "xform/ie$/X/",
            "xform/ui$/V/",
            "xform/(.)ou$/$1B/",
            "xform/in$/N/",
            "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
        ],
        PinyinSchemes.Mspy =>
        [
            "erase/^xx$/",
            "xform/^([aoe])(.*)$/O$1$2/",
            "xform/iu$/Q/",
            "xform/[iu]a$/W/",
            "xform/er$|[uv]an$/R/",
            "derive/^([nl])ve$/$1V/",
            "xform/[uv]e$/T/",
            "xform/v$|uai$/Y/",
            "xform/^sh/U/",
            "xform/^ch/I/",
            "xform/^zh/V/",
            "xform/uo$/O/",
            "xform/[uv]n$/P/",
            "xform/i?ong$/S/",
            "xform/[iu]ang$/D/",
            "xform/(.)en$/$1F/",
            "xform/(.)eng$/$1G/",
            "xform/(.)ang$/$1H/",
            "xform/ian$/M/",
            "xform/(.)an$/$1J/",
            "xform/iao$/C/",
            "xform/(.)ao$/$1K/",
            "xform/(.)ai$/$1L/",
            "xform/(.)ei$/$1Z/",
            "xform/ie$/X/",
            "xform/ui$/V/",
            "xform/(.)ou$/$1B/",
            "xform/in$/N/",
            "xform/ing$/;/",
            "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
        ],
        PinyinSchemes.Sogou =>
        [
            "erase/^xx$/",
            "xform/^([aoe])(.*)$/O$1$2/",
            "xform/iu$/Q/",
            "xform/[iu]a$/W/",
            "xform/er$|[uv]an$/R/",
            "xform/[uv]e$/T/",
            "derive/^([nl])v$/$1V/",
            "xform/v$|uai$/Y/",
            "xform/^sh/U/",
            "xform/^ch/I/",
            "xform/^zh/V/",
            "xform/uo$/O/",
            "xform/[uv]n$/P/",
            "xform/i?ong$/S/",
            "xform/[iu]ang$/D/",
            "xform/(.)en$/$1F/",
            "xform/(.)eng$/$1G/",
            "xform/(.)ang$/$1H/",
            "xform/ian$/M/",
            "xform/(.)an$/$1J/",
            "xform/iao$/C/",
            "xform/(.)ao$/$1K/",
            "xform/(.)ai$/$1L/",
            "xform/(.)ei$/$1Z/",
            "xform/ie$/X/",
            "xform/ui$/V/",
            "xform/(.)ou$/$1B/",
            "xform/in$/N/",
            "xform/ing$/;/",
            "xlit/QWRTYUIOPSDFGHJKLZXCVBNM/qwrtyuiopsdfghjklzxcvbnm/"
        ],
        _ => []
    };

    internal static string? FindLibrary(IEnumerable<string> roots) =>
        roots.SelectMany(root => new[] { "rime.dll", "librime.dll" }.Select(name => Path.Combine(root, name))).FirstOrDefault(File.Exists);

    // A valid sync after deleting the last word can contain just a YAML header.
    // Rime cannot compile a table without entries. Imported tables need no inline rows.
    internal static bool HasUserEntries(IEnumerable<string> lines)
    {
        bool body = false;
        foreach (var raw in lines)
        {
            var line = raw.Trim();
            if (line.Length == 0 || line.StartsWith('#')) continue;
            if (body || line.StartsWith("import_tables:", StringComparison.Ordinal)) return true;
            if (line == "...") body = true;
        }
        return false;
    }

    internal EnglishInput English { get; } = new();

    private void Initialize()
    {

        string dll = FindLibrary(roots) ?? throw new FileNotFoundException("未找到 Rime DLL，使用云端模式");
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException("需要 x64 Rime");
        var shared = roots.SelectMany(r => new[] { Path.Combine(r, "data"), Path.Combine(r, "rime", "data"), r })
            .FirstOrDefault(p => File.Exists(Path.Combine(p, "rime_ice.dict.yaml")) && File.Exists(Path.Combine(p, "default.yaml")))
            ?? throw new DirectoryNotFoundException("缺少 Rime 基础数据或雾凇词库");
        English.Load(Path.Combine(shared, "en_dicts", "en.dict.yaml"));
        Directory.CreateDirectory(user);
        // Install missing templates before deciding whether to attach the user dictionary.
        bool usePersonal = false;
        foreach (var src in Directory.GetFiles(templates, "*.yaml")
            .OrderBy(path => Path.GetFileName(path) == "typeflow_pinyin.schema.yaml"))
        {
            string name = Path.GetFileName(src), dst = Path.Combine(user, name);
            if (name == "typeflow_pinyin.schema.yaml")
            {
                var dictionary = Path.Combine(user, "typeflow_user.dict.yaml");
                usePersonal = File.Exists(dictionary) && HasUserEntries(File.ReadLines(dictionary));
                var patch = Path.Combine(user, "typeflow_typo.custom.yaml");
                var schema = PrepareSchema(File.ReadAllText(src), schemaOptions(), File.Exists(patch) ? File.ReadAllText(patch) : "");
                // Synced dictionaries encode phrases with space-separated syllables.
                schema = schema.Replace("table_translator@typeflow_user", "script_translator@typeflow_user");
                // Detach both references so a previous host's compiled table cannot reappear.
                if (!usePersonal)
                    schema = Regex.Replace(schema, @"(?m)^ +- (?:script_translator@)?typeflow_user[ \t]*\r?$", "");
                const string model = "wanxiang-lts-zh-hans.gram";
                if (!File.Exists(Path.Combine(user, model)) && !File.Exists(Path.Combine(shared, model)))
                    schema = schema.Replace("language: wanxiang-lts-zh-hans", "language: ''");
                // Rime's schema cache timestamps have one-second resolution. A sync can
                // toggle the translator twice in that interval during startup.
                if (!File.Exists(dst) || File.ReadAllText(dst) != schema)
                {
                    var compiled = Path.Combine(user, "build", name);
                    if (File.Exists(compiled)) File.Delete(compiled);
                    var prism = Path.Combine(user, "build", "typeflow_pinyin.prism.bin");
                    if (File.Exists(prism)) File.Delete(prism);
                    File.WriteAllText(dst, schema);
                }
            }
            else if (name.EndsWith(".schema.yaml", StringComparison.Ordinal)) File.Copy(src, dst, true);
            else if (!File.Exists(dst))
            {
                try { File.Copy(src, dst, false); }
                catch (IOException) when (File.Exists(dst)) { /* A concurrent sync supplied the file. */ }
            }
        }
        if (library == 0)
        {
            library = NativeLibrary.Load(dll, typeof(RimeEngine).Assembly, DllImportSearchPath.UseDllDirectoryForDependencies | DllImportSearchPath.System32);
            api = Marshal.GetDelegateForFunctionPointer<GetApi>(NativeLibrary.GetExport(library, "rime_get_api"))();
        }
        if (api == 0) throw new InvalidDataException("无效的 Rime API");
        // Resolve every key-path entry before advertising availability to TSF.
        Fn<Done>(3); Fn<Destroy>(15); Fn<Clear>(20); Fn<Process>(18);
        Fn<ReadCommit>(21); Fn<FreeCommit>(22); Fn<ReadContext>(23); Fn<FreeContext>(24);
        if (!initialized)
        {
            var traits = new Traits { size = Marshal.SizeOf<Traits>() - 4, shared = Utf8(shared), user = Utf8(user),
                app = Utf8("rime.typeflow"), name = Utf8("TypeFlow"), code = Utf8("TypeFlow"), version = Utf8("1"), level = 2 };
            Fn<Init>(0)(ref traits);
            Fn<Init>(2)(ref traits);
            Fn<Init>(7)(ref traits);
            initialized = true;
        }
        if (session != 0) { Fn<Destroy>(15)(session); session = 0; }
        // Deploy dependencies serially. The Windows runtime can compile independent
        // dictionary tables concurrently during full maintenance.
        if (Fn<DeployConfig>(11)("default.yaml", "config_version") == 0) throw new InvalidDataException("无法部署 Rime 基础配置");
        foreach (var schema in new[] { "melt_eng", "typeflow_shortcodes", "typeflow_user", "typeflow_pinyin" })
        {
            if (schema == "typeflow_user" && !usePersonal) continue;
            string name = schema + ".schema.yaml";
            string source = Path.Combine(user, name);
            if (!File.Exists(source)) source = Path.Combine(shared, name);
            if (!File.Exists(source) || Fn<DeploySchema>(10)(source) == 0)
                throw new InvalidDataException($"无法部署 {name}");
        }
        session = Fn<Create>(13)();
        asciiPunctuation = null;
        if (session == 0 || !File.Exists(Path.Combine(user, "build", "typeflow_pinyin.prism.bin")))
            throw new InvalidDataException("TypeFlow 词库部署失败");
        // select_schema follows get_schema_list, free_schema_list and get_current_schema.
        if (Fn<SelectSchema>(34)(session, "typeflow_pinyin") == 0) throw new InvalidDataException("无法启用 TypeFlow 全拼");
        // TypeFlow applies its privacy checks and learning preference after confirmed document edits.
        Fn<SetOption>(27)(session, "incognito_mode", 1);
        Fn<SetOption>(27)(session, "ascii_mode", 0);
    }
    internal void Redeploy(bool whenIdle = true)
    {
        lock (gate)
        {
            if (disposed) return;
            if (busy || whenIdle && composing) { pending = true; return; }
            busy = true;
            Ready = false;
            Status = "正在部署";
        }
        Changed?.Invoke();
        _ = Task.Run(() =>
        {
            string? error = null;
            try { Initialize(); }
            catch (Exception ex) { error = ex.Message; }
            bool again;
            lock (gate)
            {
                busy = false;
                Ready = error == null;
                Status = error ?? "本地引擎已就绪";
                again = pending;
                pending = false;
                if (disposed) Close();
            }
            Changed?.Invoke();
            if (again) Redeploy();
        });
    }
    public void Dispose()
    {
        lock (gate)
        {
            disposed = true;
            if (!busy) Close();
        }
    }

    private void Close()
    {
        Ready = false;
        if (session != 0) { Fn<Destroy>(15)(session); session = 0; }
        if (initialized) { Fn<Done>(3)(); initialized = false; }
        if (library != 0) { NativeLibrary.Free(library); library = api = 0; functions.Clear(); }
        foreach (var p in strings) Marshal.FreeCoTaskMem(p);
        strings.Clear();
    }


    private bool composing;
    internal void SetComposing(bool active)
    {
        lock (gate)
        {
            composing = active;
            if (!active && Ready && !busy && session != 0) Fn<Clear>(20)(session);
            if (!active && pending && !busy) { pending = false; Redeploy(); }
        }
    }
    internal Output? Key(int key, bool asciiPunct = false)
    {
        lock (gate)
        {
            if (!Ready || busy || session == 0) return null;

            // Setting an option recomputes Rime's menu and moves it back to the first page.
            if (!composing && asciiPunctuation != asciiPunct)
            {
                Fn<SetOption>(27)(session, "ascii_punct", asciiPunct ? 1 : 0);
                asciiPunctuation = asciiPunct;
            }
            // Calculator input is handled separately by the TSF server. During
            // composition these keys must never reach the punctuation processor.
            if (composing)
            {
                key = key switch
                {
                    '+' or '=' => 0xff56, // Page Down
                    '-' => 0xff55,        // Page Up
                    _ => key
                };
            }
            if (Fn<Process>(18)(session, key, 0) == 0) return null;

            var commit = new Commit { size = Marshal.SizeOf<Commit>() - 4 };
            string text = "";
            if (Fn<ReadCommit>(21)(session, ref commit) != 0)
            {
                try { text = Marshal.PtrToStringUTF8(commit.text) ?? ""; }
                finally { Fn<FreeCommit>(22)(ref commit); }
            }

            var ctx = new Context { size = Marshal.SizeOf<Context>() - 4 };
            if (Fn<ReadContext>(23)(session, ref ctx) == 0) return new("", text, [], 0, 0);
            try
            {
                string[] items = new string[Math.Clamp(ctx.menu.count, 0, 9)];
                for (int i = 0; i < items.Length; i++)
                    items[i] = Marshal.PtrToStringUTF8(Marshal.ReadIntPtr(ctx.menu.items, i * 3 * IntPtr.Size)) ?? "";
                var preedit = Marshal.PtrToStringUTF8(ctx.comp.preedit) ?? "";
                // Keep mixed-case words together despite automatic syllable spacing.
                if (preedit.Any(char.IsAsciiLetterUpper) && preedit.All(c => char.IsAsciiLetter(c) || c == ' '))
                    preedit = preedit.Replace(" ", "");
                composing = preedit.Length > 0;
                return new(preedit, text, items, ctx.menu.page, ctx.menu.highlight, Math.Clamp(ctx.menu.size, 1, 9));
            }
            finally { Fn<FreeContext>(24)(ref ctx); }
        }
    }
}
